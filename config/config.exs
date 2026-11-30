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
  # The design page loads this as a classic script from Rail's origin; it starts the overlay only there.
  design_overlay: [
    args:
      ~w(js/hooks/design_frame.js --bundle --format=iife --target=es2020 --outfile=../priv/static/assets/design_overlay.js),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ],
  # Design pages load Tailwind and the icon font from Rail, so a CDN that fails can't leave them bare text.
  # The woff2 fonts travel inside phosphor.css, since a sandboxed page's font requests carry no sign-in.
  design_kit: [
    args:
      ~w(tailwind=@tailwindcss/browser phosphor=css/design_kit.css screens=js/design_screens.js --bundle --format=iife --target=es2020 --loader:.woff2=dataurl --loader:.woff=file --loader:.ttf=file --loader:.svg=file --asset-names=[name] --outdir=../priv/static/design-kit),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ]

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

config :phoenix, :json_library, Jason

# Off until runtime.exs supplies the key in prod.
config :posthog,
  enable: false,
  in_app_otp_apps: [:rail],
  metadata: [:request_id]

config :rail, Oban,
  repo: Rail.Repo,
  queues: [
    issues: 5,
    tools: 1,
    toolchains: 1,
    git: 1,
    learnings: 2,
    learnings_embed: 5,
    support: 5,
    support_agent: 3,
    issue_chat: 3
  ],
  # A job a restart cut off stays executing, and a unique one blocks every later job, until rescued.
  lifeline: [rescue_after: {30, :minutes}],
  plugins: [
    {Oban.Plugins.Cron,
     crontab: [
       {"* * * * *", Rail.Tools.Workers.ReconcileOsProcesses},
       {"* * * * *", Rail.Workflows.Workers.StartDueWorkflows},
       {"*/5 * * * *", Rail.Tools.Workers.RefreshUsage},
       {"*/15 * * * *", Rail.Git.Workers.FetchDefaultBranches},
       {"5-59/15 * * * *", Rail.Pipeline.Workers.CheckBases},
       {"0 6 * * *", Rail.Learnings.Workers.ScheduleCurators},
       {"5 0 * * *", Rail.Issues.Workers.CloseCycleDay},
       {"*/5 * * * *", Rail.Issues.Workers.EmbedIssues},
       {"15 * * * *", Rail.Learnings.Workers.EmbedPending},
       {"20 * * * *", Rail.Issues.Workers.MoveAssetsToGcs}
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

# The one headless Chrome every QA and demo pass drives, a tab per task. It runs where sandboxes
# do and outlives Rail; what it reserves is kept back from the sandbox line. `root` is where its
# profile lives, and nil means the system temp directory. `max_per_task` is how many tabs one task's
# agents hold open at once.
config :rail, :browser, root: nil, cpus: 2, shm_size_gb: 2, max_per_task: 6

# Where agents, setup and CI run, and what is kept back for Rail, Postgres and project services.
# The machine's CPUs and memory are read at runtime; only `:docker` (prod) holds a sandbox to its share of CPU.
# A Docker sandbox is a task's own volume and, while it has work, a container whose runner dials `url`, stopped after
# `idle_minutes` with nothing running. `max_sandboxes` caps how many run at once; unset, only reserved CPUs do.
# docs/sandbox-socket.md.
config :rail, :sandbox,
  runtime: :local,
  image: "rail-sandbox:latest",
  url: "ws://localhost:4000/sandbox/socket",
  idle_minutes: 2,
  headroom_cpus: 2,
  shm_size_gb: 1

config :rail,
  config_env: config_env(),
  dev_routes: false,
  scratch_root: Path.expand("../output", __DIR__),
  tasks_root: Path.expand("../output/tasks", __DIR__),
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
