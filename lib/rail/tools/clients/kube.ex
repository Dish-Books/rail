defmodule Rail.Tools.Clients.Kube do
  @moduledoc """
  The Kubernetes API of the cluster Rail runs in, where every sandbox runs as a pod (`Rail.Tools.KubeEngine`).

  Rail reaches the API server at the cluster's own address (`KUBERNETES_SERVICE_HOST` and `_PORT`) and signs in as
  its own Kubernetes service account: the CA and the token both come from the pod's service account folder, and the
  token is read again for every request, since the kubelet rotates it. What Rail may do is the cluster's RBAC for
  that service account. Rail keeps no credential of its own.

  On a laptop, `:proxy` (`RAIL_K8S_PROXY`) names a `kubectl proxy` on loopback instead, which signs each request in
  with the developer's own kubeconfig: Rail sends it plain HTTP and no token, and holds no credential either way.

  It makes the call and hands back what the API said: `{:ok, body}` for any 2xx, `{:error, {:kube_api_error, status,
  body}}` for the rest, and `{:error, reason}` for a request that never got there or a cluster Rail is not in.
  """

  @service_account "/var/run/secrets/kubernetes.io/serviceaccount"
  @connect_timeout_ms 3_000
  @receive_timeout_ms 15_000

  def config, do: Application.get_env(:rail, :kube, [])

  @doc "Creates a PersistentVolumeClaim in `namespace`; one already there is `{:error, {:kube_api_error, 409, _}}`."
  def create_pvc(namespace, body),
    do: request(method: :post, url: "/api/v1/namespaces/#{namespace}/persistentvolumeclaims", json: body)

  @doc "Deletes PersistentVolumeClaim `name`; its disk goes once no pod holds it."
  def delete_pvc(namespace, name),
    do: request(method: :delete, url: "/api/v1/namespaces/#{namespace}/persistentvolumeclaims/#{name}")

  @doc "Creates a pod in `namespace`, returning it as the API made it, with its name."
  def create_pod(namespace, body), do: request(method: :post, url: "/api/v1/namespaces/#{namespace}/pods", json: body)

  def get_pod(namespace, name), do: request(method: :get, url: "/api/v1/namespaces/#{namespace}/pods/#{name}")

  @doc "Changes the requests of running pod `name` in place, with `body` merged into it as the pod's resize."
  def resize_pod(namespace, name, body) do
    request(
      method: :patch,
      url: "/api/v1/namespaces/#{namespace}/pods/#{name}/resize",
      headers: [{"content-type", "application/merge-patch+json"}],
      body: Jason.encode!(body)
    )
  end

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
    with {:ok, base} <- base() do
      [receive_timeout: @receive_timeout_ms, retry: false]
      |> Keyword.merge(base)
      |> Keyword.merge(opts)
      |> Req.request(Keyword.get(config(), :req_options, []))
      |> case do
        {:ok, %Req.Response{status: status, body: body}} when status in 200..299 -> {:ok, body}
        {:ok, %Req.Response{status: status, body: body}} -> {:error, {:kube_api_error, status, body}}
        {:error, exception} -> {:error, exception}
      end
    end
  end

  defp base do
    case Keyword.get(config(), :proxy) do
      proxy when is_binary(proxy) -> proxy(proxy)
      nil -> in_cluster()
    end
  end

  defp proxy(proxy) do
    case URI.parse(proxy) do
      %URI{scheme: "http", host: host} when host in ["127.0.0.1", "localhost", "::1"] ->
        {:ok, base_url: proxy, connect_options: [timeout: @connect_timeout_ms]}

      _elsewhere ->
        {:error, {:proxy_not_loopback, proxy}}
    end
  end

  defp in_cluster do
    config = config()

    with {:ok, cluster} <- cluster(config),
         {:ok, token} <- token(config) do
      {:ok,
       base_url: cluster.server,
       auth: {:bearer, token},
       connect_options: [timeout: @connect_timeout_ms, transport_opts: [verify: :verify_peer, cacerts: cluster.cacerts]]}
    end
  end

  defp token(config) do
    path = config |> Keyword.get(:service_account_dir, @service_account) |> Path.join("token")

    case File.read(path) do
      {:ok, token} -> {:ok, String.trim(token)}
      {:error, reason} -> {:error, {:no_service_account_token, reason}}
    end
  end
end
