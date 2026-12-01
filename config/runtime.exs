import Config

if config_env() == :dev and File.exists?(".env"), do: Dotenv.load!()

# Tests read no environment of their own. A developer whose shell (or whose
# parent checkout's .env, which mise loads) carries a real GITHUB_APP_ID would
# otherwise be running a different suite from CI's, and find a test failing that
# has nothing to do with their change.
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

# Access signs people in when both are set: the team's bare host, such as `team.cloudflareaccess.com`,
# and the application's audience tag. `sandbox_aud` is the tag of the app on /sandbox/socket, which a runner
# reaching Rail through Cloudflare must carry a token of; it is not a secret.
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

# Goth reads GOOGLE_APPLICATION_CREDENTIALS(_JSON), or the metadata server when neither is set.
config :rail, :goth_enabled, config_env() == :prod or get_env.("ENABLE_GOTH", nil) == "true"

# The one gate on invoking an agent CLI. Read here so app code never touches the
# environment directly.
config :rail, :no_dispatch, get_env.("RAIL_NO_DISPATCH", nil) == "1"

# The private bucket a Rail-tracked issue's screenshots and demo videos are kept in, over the S3 API: R2's endpoint
# (https://<account>.r2.cloudflarestorage.com), GCS's (https://storage.googleapis.com) or S3's. R2 and S3 need both
# keys. On GCS leave them unset, and Rail signs in as its own Google identity through Goth. Tests sign with SigV4.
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
  # JSON lines, so the cluster's log agent keeps level and metadata as fields.
  config :logger, :default_handler, formatter: LoggerJSON.Formatters.Basic.new(metadata: :all)

  # Shares dishbooks' PostHog project; `service` tells rail's errors apart there.
  if posthog_api_key = System.get_env("POSTHOG_API_KEY") do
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

  # Rail reaches Cloud SQL at its private IP, encrypted. DATABASE_CA_CERT is the instance's server CA, as the PEM itself
  # or a path to it; with it set Rail insists on TLS and checks the server's certificate against it. Cloud SQL's
  # certificate names no IP, so the chain is checked and the hostname is not, as libpq's verify-ca does. Unset, as for
  # a Postgres on localhost, Rail connects without TLS.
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

  # The release bakes these roots in at build time; a host that keeps state elsewhere points them here.
  if scratch_root = System.get_env("RAIL_SCRATCH_ROOT"), do: config(:rail, scratch_root: scratch_root)
  if tasks_root = System.get_env("RAIL_TASKS_ROOT"), do: config(:rail, tasks_root: tasks_root)
  if backends_root = System.get_env("RAIL_BACKENDS_ROOT"), do: config(:rail, backends_root: backends_root)
end

# Where sandboxes run, in prod and on a developer's laptop alike; the suite sets its own.
if config_env() != :test do
  # `key=value` pairs, comma separated; a toleration is `key=value:Effect`.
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
    seed_checkout: System.get_env("RAIL_K8S_SEED_CHECKOUT", "/workspace")

  # A laptop's Rail reaches its cluster through `kubectl proxy` on loopback; in a cluster, leave it unset.
  if proxy = System.get_env("RAIL_K8S_PROXY"), do: config(:rail, :kube, proxy: proxy)

  # Every agent, setup and CI command runs in its task's pod in this cluster, whose runner dials the socket's own
  # listener through its Service. Rail reaches the cluster's API as its Google identity (Workload Identity). On a
  # laptop with Docker Desktop's cluster, pods reach Rail as host.docker.internal, which Docker brings to loopback.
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
    idle_minutes: String.to_integer(System.get_env("RAIL_SANDBOX_IDLE_MINUTES", "2")),
    # CIDRs a host or runner may dial Rail from directly, without Cloudflare (the pods'); loopback always may.
    private_networks: "RAIL_PRIVATE_NETWORKS" |> System.get_env("") |> String.split([",", " "], trim: true)
end
