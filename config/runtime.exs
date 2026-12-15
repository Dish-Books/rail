import Config

if config_env() == :dev and File.exists?(".env"), do: Dotenv.load!()

get_env = fn name, default ->
  if config_env() == :test, do: default, else: System.get_env(name, default)
end

cloak_key =
  if config_env() == :prod do
    System.fetch_env!("CLOAK_KEY_V1")
  else
    get_env.("CLOAK_KEY_V1", "L2zKQh+tDxkUH94a2O+oa8Mae3mryHitrR/LrYABeNA=")
  end

config :rail, Rail.Vault,
  ciphers: [
    aes_gcm: {Cloak.Ciphers.AES.GCM, tag: "AES.GCM.V1", key: Base.decode64!(cloak_key), iv_length: 12}
  ]

config :rail, :cloudflare_access,
  team_domain: get_env.("CF_ACCESS_TEAM_DOMAIN", nil),
  aud: get_env.("CF_ACCESS_AUD", nil),
  sandbox_aud: get_env.("CF_ACCESS_SANDBOX_AUD", "98745509115be6db9cc2d0df8f46dd3144cd4a0b44de16aa79ee86b39700eb10")

config :rail, :git,
  bot_name: "Rail",
  bot_email: "rail[bot]@railai.dev"

config :rail, :github,
  app_id: get_env.("GITHUB_APP_ID", "test_app_id"),
  private_key: get_env.("GITHUB_APP_PRIVATE_KEY", "test/support/fixtures/github_app.pem"),
  webhook_secret: get_env.("GITHUB_WEBHOOK_SECRET", "github_webhook_secret")

config :rail, :goth_enabled, config_env() == :prod or get_env.("ENABLE_GOTH", nil) == "true"
config :rail, :no_dispatch, get_env.("RAIL_NO_DISPATCH", nil) == "1"

config :rail, :object_storage,
  endpoint: get_env.("STORAGE_ENDPOINT", "https://storage.test"),
  region: get_env.("STORAGE_REGION", "auto"),
  bucket: get_env.("STORAGE_BUCKET", "rail_bucket"),
  access_key_id: get_env.("STORAGE_ACCESS_KEY_ID", if(config_env() == :test, do: "storage_access_key_id")),
  secret_access_key: get_env.("STORAGE_SECRET_ACCESS_KEY", if(config_env() == :test, do: "storage_secret_access_key"))

config :rail, :slack_oauth,
  client_id: get_env.("SLACK_CLIENT_ID", "slack_client_id"),
  client_secret: get_env.("SLACK_CLIENT_SECRET", "slack_client_secret")

config :ueberauth, Ueberauth.Strategy.Github.OAuth,
  client_id: get_env.("GITHUB_CLIENT_ID", "github_client_id"),
  client_secret: get_env.("GITHUB_CLIENT_SECRET", "github_client_secret")

if config_env() == :prod do
  config :logger, :default_handler, formatter: LoggerJSON.Formatters.Basic.new(metadata: :all)

  if posthog_api_key = System.get_env("POSTHOG_API_KEY") do
    config :opentelemetry, traces_exporter: :otlp

    config :opentelemetry_exporter,
      otlp_protocol: :http_protobuf,
      otlp_endpoint: "https://us.i.posthog.com/i",
      otlp_headers: [{"authorization", "Bearer #{posthog_api_key}"}]

    config :posthog,
      enable: true,
      api_key: posthog_api_key,
      api_host: "https://us.i.posthog.com",
      global_properties: %{service: "rail"}
  end

  config :rail, Rail.Repo,
    url: System.fetch_env!("DATABASE_URL"),
    pool_size: String.to_integer(System.get_env("POOL_SIZE", "10")),
    socket_options: if(System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: [])

  case System.get_env("DATABASE_CA_CERT", "") do
    "" ->
      :ok

    ca ->
      pem = if String.contains?(ca, "-----BEGIN"), do: ca, else: File.read!(ca)
      cacerts = for {:Certificate, der, _} <- :public_key.pem_decode(pem), do: der
      if cacerts == [], do: raise("DATABASE_CA_CERT holds no PEM certificate")

      config :rail, Rail.Repo, ssl: [verify: :verify_peer, cacerts: cacerts, server_name_indication: :disable]
  end

  config :rail, RailWeb.Endpoint,
    url: [host: System.fetch_env!("PHX_HOST"), port: 443, scheme: "https"],
    http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: String.to_integer(System.get_env("PORT", "4000"))],
    secret_key_base: System.fetch_env!("SECRET_KEY_BASE"),
    server: System.get_env("PHX_SERVER") != nil

  if cache_root = System.get_env("RAIL_CACHE_ROOT"), do: config(:rail, cache_root: cache_root)
  if backends_root = System.get_env("RAIL_BACKENDS_ROOT"), do: config(:rail, backends_root: backends_root)
end

if config_env() != :test do
  if url = System.get_env("RAIL_GITHUB_GIT_URL"), do: config(:rail, github_git_url: url)

  pairs = fn name -> name |> System.get_env("") |> String.split(",", trim: true) |> Enum.map(&String.trim/1) end

  config :rail, :browser, max_per_task: String.to_integer(System.get_env("RAIL_BROWSER_MAX_PER_TASK", "6"))

  config :rail, :k8s,
    namespace: System.get_env("RAIL_K8S_NAMESPACE", "rail-sandboxes"),
    storage_class: System.get_env("RAIL_K8S_STORAGE_CLASS"),
    disk_gb: String.to_integer(System.get_env("RAIL_K8S_DISK_GB", "20")),
    node_selector: Map.new(pairs.("RAIL_K8S_NODE_SELECTOR"), &(&1 |> String.split("=", parts: 2) |> List.to_tuple())),
    tolerations:
      Enum.map(pairs.("RAIL_K8S_TOLERATIONS"), fn toleration ->
        [pair, effect] = String.split(toleration, ":", parts: 2)
        [key, value] = String.split(pair, "=", parts: 2)
        %{"key" => key, "operator" => "Equal", "value" => value, "effect" => effect}
      end),
    browser_image: System.get_env("RAIL_K8S_BROWSER_IMAGE", "chromedp/headless-shell:latest"),
    browser_command: System.get_env("RAIL_K8S_BROWSER_COMMAND", "/headless-shell/headless-shell"),
    seed_checkout: System.get_env("RAIL_K8S_SEED_CHECKOUT", "/workspace")

  if proxy = System.get_env("RAIL_K8S_PROXY"), do: config(:rail, :kube, proxy: proxy)

  config :rail, :sandbox,
    url:
      if(config_env() == :prod,
        do: System.fetch_env!("RAIL_SANDBOX_URL"),
        else: System.get_env("RAIL_SANDBOX_URL", "ws://host.docker.internal:4001/sandbox/socket")
      ),
    listen_port: String.to_integer(System.get_env("RAIL_SANDBOX_LISTEN_PORT", "4001")),
    listen_addresses:
      "RAIL_SANDBOX_LISTEN_ADDRESSES"
      |> System.get_env(if(config_env() == :prod, do: "0.0.0.0", else: "127.0.0.1"))
      |> String.split([",", " "], trim: true),
    k8s_ready_ms: String.to_integer(System.get_env("RAIL_K8S_READY_MS", "180000")),
    idle_seconds: String.to_integer(System.get_env("RAIL_SANDBOX_IDLE_SECONDS", "30")),
    private_networks: "RAIL_PRIVATE_NETWORKS" |> System.get_env("") |> String.split([",", " "], trim: true)
end
