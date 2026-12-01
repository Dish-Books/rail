defmodule Rail.Tools.Clients.Kube do
  @moduledoc """
  The Kubernetes API of the cluster a k8s host's sandboxes run in (docs/k8s-host.md).

  Rail reaches it with a kubeconfig, `RAIL_KUBECONFIG`, or, inside a cluster, with the pod's own service account. A
  kubeconfig's user is a bearer token, a token file or a client certificate; an `exec` plugin, such as GKE's
  `gke-gcloud-auth-plugin`, is not run, so Rail's kubeconfig holds a service account's token instead.

  It makes the call and hands back what the API said: `{:ok, body}` for any 2xx, `{:error, {:kube_api_error, status,
  body}}` for the rest, and `{:error, reason}` for a request that never got there, or a cluster Rail has no way to.
  """

  @in_cluster "/var/run/secrets/kubernetes.io/serviceaccount"
  @connect_timeout_ms 3_000
  @receive_timeout_ms 15_000

  def config, do: Application.get_env(:rail, :kube, [])

  @doc "The API server's version, which says it answers."
  def version(context), do: request(context, method: :get, url: "/version")

  @doc "The nodes carrying `selector`, a `key=value` label."
  def list_nodes(context, selector),
    do: request(context, method: :get, url: "/api/v1/nodes", params: [labelSelector: selector])

  @doc "Creates a PersistentVolumeClaim in `namespace`; one already there is `{:error, {:kube_api_error, 409, _}}`."
  def create_pvc(context, namespace, body),
    do: request(context, method: :post, url: "/api/v1/namespaces/#{namespace}/persistentvolumeclaims", json: body)

  @doc "Deletes PersistentVolumeClaim `name`; its disk goes once no pod holds it."
  def delete_pvc(context, namespace, name),
    do: request(context, method: :delete, url: "/api/v1/namespaces/#{namespace}/persistentvolumeclaims/#{name}")

  @doc "Creates a pod in `namespace`, returning it as the API made it, with its name."
  def create_pod(context, namespace, body),
    do: request(context, method: :post, url: "/api/v1/namespaces/#{namespace}/pods", json: body)

  def get_pod(context, namespace, name),
    do: request(context, method: :get, url: "/api/v1/namespaces/#{namespace}/pods/#{name}")

  @doc "The pods in `namespace` carrying label `selector`."
  def list_pods(context, namespace, selector),
    do: request(context, method: :get, url: "/api/v1/namespaces/#{namespace}/pods", params: [labelSelector: selector])

  @doc "Deletes pod `name`, giving its containers `grace_seconds` after TERM."
  def delete_pod(context, namespace, name, grace_seconds) do
    request(context,
      method: :delete,
      url: "/api/v1/namespaces/#{namespace}/pods/#{name}",
      json: %{"apiVersion" => "v1", "kind" => "DeleteOptions", "gracePeriodSeconds" => grace_seconds}
    )
  end

  @doc "Adds `container` to running pod `name` as an ephemeral container, in its namespaces and with its volumes."
  def add_ephemeral_container(context, namespace, name, container) do
    request(context,
      method: :patch,
      url: "/api/v1/namespaces/#{namespace}/pods/#{name}/ephemeralcontainers",
      headers: [{"content-type", "application/strategic-merge-patch+json"}],
      body: Jason.encode!(%{"spec" => %{"ephemeralContainers" => [container]}})
    )
  end

  @doc """
  The cluster as Rail reaches it under kubeconfig `context` (nil for its current one): `{:ok, %{server, auth, tls}}`,
  or `{:error, reason}` when it has none. `config` is `:kubeconfig`, its path, or else what a pod in the cluster
  has: `:service_host` and `:service_port` (`KUBERNETES_SERVICE_HOST` and `_PORT` by default) and
  `:service_account_dir`, where its token and the cluster's CA are.
  """
  def cluster(context, config \\ config()) do
    case Keyword.get(config, :kubeconfig) do
      path when is_binary(path) and path != "" -> from_kubeconfig(path, context)
      _none -> in_cluster(config)
    end
  end

  defp request(context, opts) do
    with {:ok, cluster} <- cluster(context) do
      [
        base_url: cluster.server,
        connect_options: [timeout: @connect_timeout_ms, transport_opts: cluster.tls],
        receive_timeout: @receive_timeout_ms,
        retry: false
      ]
      |> then(&if(cluster.auth, do: [{:auth, cluster.auth} | &1], else: &1))
      |> Keyword.merge(opts)
      |> Req.request(Keyword.get(config(), :req_options, []))
      |> case do
        {:ok, %Req.Response{status: status, body: body}} when status in 200..299 -> {:ok, body}
        {:ok, %Req.Response{status: status, body: body}} -> {:error, {:kube_api_error, status, body}}
        {:error, exception} -> {:error, exception}
      end
    end
  end

  defp from_kubeconfig(path, context) do
    with {:ok, kubeconfig} <- read_yaml(path),
         name = context || kubeconfig["current-context"],
         {:ok, %{"cluster" => cluster_name, "user" => user_name}} <- named(kubeconfig, "contexts", "context", name),
         {:ok, cluster} <- named(kubeconfig, "clusters", "cluster", cluster_name),
         {:ok, user} <- named(kubeconfig, "users", "user", user_name),
         {:ok, ca} <- ca(cluster, Path.dirname(path)),
         {:ok, auth, cert} <- user(user, Path.dirname(path)) do
      {:ok, %{server: String.trim_trailing(cluster["server"], "/"), auth: auth, tls: tls(cluster, ca, cert)}}
    end
  end

  defp in_cluster(config) do
    dir = Keyword.get(config, :service_account_dir, @in_cluster)

    with host when is_binary(host) <-
           Keyword.get_lazy(config, :service_host, fn -> System.get_env("KUBERNETES_SERVICE_HOST") end) ||
             {:error, :no_cluster},
         port = Keyword.get_lazy(config, :service_port, fn -> System.get_env("KUBERNETES_SERVICE_PORT", "443") end),
         {:ok, token} <- File.read(Path.join(dir, "token")),
         {:ok, ca} <- pem_certs(File.read(Path.join(dir, "ca.crt"))) do
      host = if String.contains?(host, ":"), do: "[#{host}]", else: host
      {:ok, %{server: "https://#{host}:#{port}", auth: {:bearer, String.trim(token)}, tls: tls(%{}, ca, nil)}}
    end
  end

  defp read_yaml(path) do
    case YamlElixir.read_from_file(path) do
      {:ok, %{} = yaml} -> {:ok, yaml}
      {:ok, _other} -> {:error, {:kubeconfig, "#{path} is not a kubeconfig"}}
      {:error, reason} -> {:error, {:kubeconfig, "#{path}: #{Exception.message(reason)}"}}
    end
  end

  defp named(kubeconfig, list, key, name) do
    case Enum.find(kubeconfig[list] || [], &(&1["name"] == name)) do
      %{^key => %{} = entry} -> {:ok, entry}
      _missing -> {:error, {:kubeconfig, "no #{key} #{inspect(name)}"}}
    end
  end

  defp ca(%{"certificate-authority-data" => data}, _dir), do: pem_certs(Base.decode64(data))
  defp ca(%{"certificate-authority" => file}, dir), do: pem_certs(File.read(Path.expand(file, dir)))
  defp ca(%{}, _dir), do: {:ok, nil}

  defp user(%{"exec" => _plugin} = user, _dir) when not is_map_key(user, "token"),
    do: {:error, {:kubeconfig, "an exec plugin is not run; give Rail's user a service account token"}}

  defp user(%{"token" => token}, _dir), do: {:ok, {:bearer, token}, nil}

  defp user(%{"tokenFile" => file}, dir) do
    with {:ok, token} <- File.read(Path.expand(file, dir)), do: {:ok, {:bearer, String.trim(token)}, nil}
  end

  defp user(%{} = user, dir) do
    with {:ok, cert} <- pem(user, "client-certificate", dir),
         {:ok, key} <- pem(user, "client-key", dir),
         [{:Certificate, cert_der, _info} | _rest] <- :public_key.pem_decode(cert),
         [{type, key_der, _info} | _rest] <- :public_key.pem_decode(key) do
      {:ok, nil, [cert: cert_der, key: {type, key_der}]}
    else
      {:error, reason} -> {:error, reason}
      _not_pem -> {:error, {:kubeconfig, "the user's client certificate or key is not PEM"}}
    end
  end

  defp pem(user, field, dir) do
    case {user["#{field}-data"], user[field]} do
      {data, _file} when is_binary(data) ->
        with :error <- Base.decode64(data), do: {:error, {:kubeconfig, "#{field}-data is not base64"}}

      {nil, file} when is_binary(file) ->
        File.read(Path.expand(file, dir))

      {nil, nil} ->
        {:error, {:kubeconfig, "the user has no token or client certificate"}}
    end
  end

  defp pem_certs({:ok, pem}), do: {:ok, for({:Certificate, der, _info} <- :public_key.pem_decode(pem), do: der)}
  defp pem_certs(:error), do: {:error, {:kubeconfig, "certificate-authority-data is not base64"}}
  defp pem_certs({:error, reason}), do: {:error, reason}

  defp tls(%{"insecure-skip-tls-verify" => true}, _ca, cert), do: [verify: :verify_none] ++ (cert || [])
  defp tls(_cluster, nil, cert), do: (cert || []) ++ [verify: :verify_peer, cacerts: :public_key.cacerts_get()]
  defp tls(_cluster, ca, cert), do: (cert || []) ++ [verify: :verify_peer, cacerts: ca]
end
