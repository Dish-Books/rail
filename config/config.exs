import Config

config :elixir, :time_zone_database, Tz.TimeZoneDatabase

config :esbuild,
  version: "0.28.2",
  rail: [
    args:
      ~w(js/app.js --bundle --splitting --format=esm --chunk-names=chunks/[name]-[hash] --target=es2020 --outdir=../priv/static/assets --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ],
  design_overlay: [
    args:
      ~w(js/hooks/design_frame.js --bundle --format=iife --target=es2020 --outfile=../priv/static/assets/design_overlay.js),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ],
  design_kit: [
    args:
      ~w(tailwind=@tailwindcss/browser phosphor=css/design_kit.css screens=js/design_screens.js --bundle --format=iife --target=es2020 --loader:.woff2=dataurl --loader:.woff=file --loader:.ttf=file --loader:.svg=file --asset-names=[name] --outdir=../priv/static/design-kit),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ]

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

config :opentelemetry,
  resource: %{service: %{name: "rail"}},
  traces_exporter: :none,
  text_map_propagators: [:trace_context, :baggage]

config :phoenix, :json_library, Jason

config :posthog,
  enable: false,
  in_app_otp_apps: [:rail],
  metadata: [:request_id]

config :rail, Oban,
  repo: Rail.Repo,
  queues: [
    issues: 5,
    tools: 1,
    git: 1,
    learnings: 2,
    learnings_embed: 5,
    support: 5,
    support_agent: 3,
    issue_chat: 3,
    testing_agent: 3
  ],
  lifeline: [rescue_after: {30, :minutes}],
  plugins: [
    {Oban.Plugins.Cron,
     crontab: [
       {"* * * * *", Rail.Tools.Workers.ReconcileOsProcesses},
       {"* * * * *", Rail.Workflows.Workers.StartDueWorkflows},
       {"* * * * *", Rail.Support.Workers.RecoverSupportDrafts},
       {"*/5 * * * *", Rail.Tools.Workers.RefreshUsage},
       {"*/15 * * * *", Rail.Git.Workers.FetchDefaultBranches},
       {"5-59/15 * * * *", Rail.Pipeline.Workers.CheckBases},
       {"0 6 * * *", Rail.Learnings.Workers.ScheduleCurators},
       {"5 0 * * *", Rail.Issues.Workers.CloseCycleDay},
       {"*/5 * * * *", Rail.Issues.Workers.EmbedIssues},
       {"15 * * * *", Rail.Learnings.Workers.EmbedPending}
     ]}
  ]

config :rail, Rail.Cache,
  gc_interval: to_timeout(hour: 12),
  max_size: 100_000,
  allocated_memory: 100_000_000,
  gc_memory_check_interval: to_timeout(second: 30)

config :rail, Rail.Repo,
  types: Rail.PostgrexTypes,
  migration_primary_key: [type: :text],
  migration_timestamps: [type: :utc_datetime_usec]

config :rail, RailWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: RailWeb.ErrorHTML, json: RailWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Rail.PubSub,
  live_view: [signing_salt: "rail_lv_salt_1234"]

config :rail, :browser, max_per_task: 6
config :rail, :sandbox, url: "ws://localhost:4001/sandbox/socket", idle_seconds: 30

config :rail,
  config_env: config_env(),
  dev_routes: false,
  cache_root: Path.expand("../output", __DIR__),
  ecto_repos: [Rail.Repo],
  generators: [timestamp_type: :utc_datetime_usec]

config :tailwind,
  version: "4.3.5",
  rail: [
    args: ~w(
      --input=css/app.css
      --output=../priv/static/assets/app.css
    ),
    cd: Path.expand("../assets", __DIR__)
  ]

config :ueberauth, Ueberauth,
  providers: [
    github: {Ueberauth.Strategy.Github, [default_scope: "read:user,user:email,repo"]}
  ]

import_config "#{config_env()}.exs"
