defmodule Rail.Tools.Clients.Kube do
  @moduledoc """
  The Kubernetes API of the cluster Rail runs in, where a k8s host's sandboxes run (docs/k8s-host.md).

  Rail reaches the API server at the cluster's own address (`KUBERNETES_SERVICE_HOST` and `_PORT`), trusting the
  cluster's CA from the pod's service account folder, and authenticates as its Google service account: each request
  carries Goth's access token, which GKE accepts, got from the GKE metadata server through Workload Identity. What
  that identity may do is the cluster's RBAC for its email. No Kubernetes token is kept anywhere.

  It makes the call and hands back what the API said: `{:ok, body}` for any 2xx, `{:error, {:kube_api_error, status,
  body}}` for the rest, and `{:error, reason}` for a request that never got there or a cluster Rail is not in.
  """

  @service_account "/var/run/secrets/kubernetes.io/serviceaccount"
  @connect_timeout_ms 3_000
  @receive_timeout_ms 15_000

  def config, do: Application.get_env(:rail, :kube, [])

  @doc "The API server's version, which says it answers."
  def version, do: request(method: :get, url: "/version")

  @doc "The nodes carrying `selector`, labels as `key=value,key=value`."
  def list_nodes(selector), do: request(method: :get, url: "/api/v1/nodes", params: [labelSelector: selector])

  @doc "Creates a PersistentVolumeClaim in `namespace`; one already there is `{:error, {:kube_api_error, 409, _}}`."
  def create_pvc(namespace, body),
    do: request(method: :post, url: "/api/v1/namespaces/#{namespace}/persistentvolumeclaims", json: body)

  @doc "Deletes PersistentVolumeClaim `name`; its disk goes once no pod holds it."
  def delete_pvc(namespace, name),
    do: request(method: :delete, url: "/api/v1/namespaces/#{namespace}/persistentvolumeclaims/#{name}")

  @doc "Creates a pod in `namespace`, returning it as the API made it, with its name."
  def create_pod(namespace, body), do: request(method: :post, url: "/api/v1/namespaces/#{namespace}/pods", json: body)

  def get_pod(namespace, name), do: request(method: :get, url: "/api/v1/namespaces/#{namespace}/pods/#{name}")

  @doc "The pods in `namespace` carrying label `selector`."
  def list_pods(namespace, selector),
    do: request(method: :get, url: "/api/v1/namespaces/#{namespace}/pods", params: [labelSelector: selector])

  @doc "Deletes pod `name`, giving its containers `grace_seconds` after TERM."
  def delete_pod(namespace, name, grace_seconds) do
    request(
      method: :delete,
      url: "/api/v1/namespaces/#{namespace}/pods/#{name}",
      json: %{"apiVersion" => "v1", "kind" => "DeleteOptions", "gracePeriodSeconds" => grace_seconds}
    )
  end

  @doc "Adds `container` to running pod `name` as an ephemeral container, in its namespaces and with its volumes."
  def add_ephemeral_container(namespace, name, container) do
    request(
      method: :patch,
      url: "/api/v1/namespaces/#{namespace}/pods/#{name}/ephemeralcontainers",
      headers: [{"content-type", "application/strategic-merge-patch+json"}],
      body: Jason.encode!(%{"spec" => %{"ephemeralContainers" => [container]}})
    )
  end

  @doc """
  The API server as Rail reaches it from its pod: `{:ok, %{server, cacerts}}`, or `{:error, :not_in_cluster}` when
  Rail runs in none. `config` may name `:service_host` and `:service_port` (by default `KUBERNETES_SERVICE_HOST` and
  `_PORT`) and `:service_account_dir`, where the cluster's CA is.
  """
  def cluster(config \\ config()) do
    dir = Keyword.get(config, :service_account_dir, @service_account)
    host = Keyword.get_lazy(config, :service_host, fn -> System.get_env("KUBERNETES_SERVICE_HOST") end)
    port = Keyword.get_lazy(config, :service_port, fn -> System.get_env("KUBERNETES_SERVICE_PORT", "443") end)

    with host when is_binary(host) <- host || {:error, :not_in_cluster},
         {:ok, pem} <- File.read(Path.join(dir, "ca.crt")) do
      host = if String.contains?(host, ":"), do: "[#{host}]", else: host
      cacerts = for {:Certificate, der, _info} <- :public_key.pem_decode(pem), do: der
      {:ok, %{server: "https://#{host}:#{port}", cacerts: cacerts}}
    end
  end

  defp request(opts) do
    with {:ok, cluster} <- cluster(),
         {:ok, token} <- token() do
      [
        base_url: cluster.server,
        auth: {:bearer, token},
        connect_options: [
          timeout: @connect_timeout_ms,
          transport_opts: [verify: :verify_peer, cacerts: cluster.cacerts]
        ],
        receive_timeout: @receive_timeout_ms,
        retry: false
      ]
      |> Keyword.merge(opts)
      |> Req.request(Keyword.get(config(), :req_options, []))
      |> case do
        {:ok, %Req.Response{status: status, body: body}} when status in 200..299 -> {:ok, body}
        {:ok, %Req.Response{status: status, body: body}} -> {:error, {:kube_api_error, status, body}}
        {:error, exception} -> {:error, exception}
      end
    end
  end

  # Rail's Google identity, through Workload Identity. Goth exits when its server is slow or gone and raises when no
  # credentials resolve; either fails the one request.
  defp token do
    if Rail.goth_enabled?() do
      case Goth.fetch(Rail.Goth) do
        {:ok, %{token: token}} -> {:ok, token}
        {:error, reason} -> {:error, {:goth_unavailable, reason}}
      end
    else
      {:error, :goth_disabled}
    end
  catch
    :exit, reason -> {:error, {:goth_unavailable, reason}}
  end
end
