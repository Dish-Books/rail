defmodule Rail do
  @moduledoc """
  Rail's own settings, each read when asked, in one place a test can stub for
  itself without changing them for the tests beside it.
  """

  @doc "Where sandboxes run: `:local`, beside Rail, or `:docker`, each in a container of its own."
  def sandbox_runtime, do: sandbox(:runtime, :local)

  @doc "The image a Docker sandbox is created from."
  def sandbox_image, do: sandbox(:image, "rail-sandbox:latest")

  @doc "Where a sandbox's runner dials Rail's socket: under Docker, the socket's own listener on the sandbox network."
  def sandbox_url, do: sandbox(:url, "ws://localhost:4000/sandbox/socket")

  @doc """
  The Docker network every sandbox is on, `%{name: name, subnet: cidr, gateway: ip}`: a bridge of its own, whose
  sandboxes reach neither each other nor anything of the host's but the socket's listener on its gateway.
  """
  def sandbox_network do
    %{
      name: sandbox(:network, "rail-sandboxes"),
      subnet: sandbox(:network_subnet, "172.30.0.0/24"),
      gateway: sandbox(:network_gateway, "172.30.0.1")
    }
  end

  @doc "The port on the sandbox network's gateway where Rail serves `/sandbox/socket` and nothing else."
  def sandbox_listen_port, do: sandbox(:listen_port, 4001)

  @doc """
  The addresses besides the sandbox network's gateway where the same listener serves `/sandbox/socket`: `0.0.0.0` in
  Rail's own pod, where a k8s host's pods dial it through a Service (docs/k8s-host.md). None by default.
  """
  def sandbox_listen_addresses, do: sandbox(:listen_addresses, [])

  @doc "The image of the Postgres each Docker sandbox gets of its own, on its loopback."
  def sandbox_postgres_image, do: sandbox(:postgres_image, "pgvector/pgvector:pg17-trixie")

  @doc "Where Rail's design kit is built, which a design turn in a sandbox gets a copy of."
  def design_kit_dir, do: Application.app_dir(:rail, "priv/static/design-kit")

  @doc "How long a sandbox's Postgres has to answer before its sandbox fails to start, in milliseconds."
  def sandbox_postgres_ready_ms, do: sandbox(:postgres_ready_ms, 60_000)

  @doc """
  How long a k8s sandbox's pod has to be scheduled, pull its images and have its Postgres answer, in milliseconds.
  """
  def k8s_ready_ms, do: sandbox(:k8s_ready_ms, 180_000)

  @doc "How many sandboxes' containers this host runs at once, or nil for no cap beyond the CPUs commands reserve."
  def max_sandboxes, do: sandbox(:max_sandboxes, nil)

  @doc "The CIDRs, such as `10.0.0.0/8`, a host or runner may reach the sandbox sockets from without Cloudflare."
  def private_networks, do: sandbox(:private_networks, [])

  @doc "How long a sandbox's container stays up with nothing running, in minutes, before it is stopped."
  def sandbox_idle_minutes, do: sandbox(:idle_minutes, 2)

  @doc "How long a pass's sandbox has to connect and check its checkout out before the pass gives up, in milliseconds."
  def pass_ready_ms, do: sandbox(:pass_ready_ms, 60_000)

  @doc "Where the runner's binaries for each Linux architecture are, as `linux-<arch>/rail-runner`."
  def runner_dir, do: sandbox(:runner_dir, Path.expand("../runner/dist", __DIR__))

  @doc "The Docker volume of toolchains a sandbox reads at `mise_data_dir/0`, or nil for none."
  def toolchain_volume, do: sandbox(:toolchain_volume, nil)

  @doc "Where mise keeps the toolchains Rail installs, which a sandbox reads and never writes; nil when unset."
  def mise_data_dir, do: System.get_env("MISE_DATA_DIR")

  @doc "The shared memory a Docker sandbox gets, in GB, so a headless Chrome in it has room."
  def sandbox_shm_size_gb, do: sandbox(:shm_size_gb, 1)

  @doc "The CPUs kept back from sandboxes for Rail, Postgres and project services."
  def sandbox_headroom_cpus, do: sandbox(:headroom_cpus, 0)

  @doc "The CPUs the local runtime is fixed to, or nil to read the machine's."
  def local_cpus, do: sandbox(:local_cpus, nil)

  @doc "The memory the local runtime is fixed to, in GB, or nil to read the machine's."
  def local_memory_gb, do: sandbox(:local_memory_gb, nil)

  @doc "Where the shared browser keeps its profile, and the address Chrome writes into it."
  def browser_root, do: browser(:root, nil) || Path.join([System.tmp_dir!(), "rail", "browser"])

  @doc "The CPUs the shared browser's container is given, and kept back from the sandbox line."
  def browser_cpus, do: browser(:cpus, 2)

  @doc "The shared memory the browser's container gets, in GB; Chrome renders every tab through it."
  def browser_shm_size_gb, do: browser(:shm_size_gb, 2)

  @doc "The browsers one task may hold open at once; an agent asking for one beyond it waits for another to close."
  def browser_max_per_task, do: browser(:max_per_task, 6)

  @doc "How long an agent waits for one of its task's browsers to close before it is refused one, in milliseconds."
  def browser_slot_wait_ms, do: browser(:slot_wait_ms, to_timeout(minute: 10))

  @doc "Whether Rail adopts in-flight processes as it boots."
  def adopt_on_boot?, do: Application.get_env(:rail, :adopt_on_boot, true)

  @doc "Where scratch directories live, outside any repository."
  def scratch_root, do: Application.get_env(:rail, :scratch_root) || Path.join(File.cwd!(), "output")

  @doc "Where each task's own clone of its project lives."
  def tasks_root, do: Application.get_env(:rail, :tasks_root) || Path.join(File.cwd!(), "output/tasks")

  @doc "How long, in milliseconds, a task's checkout counts as synced into its repository after a sync starts."
  def checkout_sync_ms, do: Application.get_env(:rail, :checkout_sync_ms, 2_000)

  @doc "Whether Goth runs, so Rail can reach Google for embeddings."
  def goth_enabled?, do: Application.get_env(:rail, :goth_enabled, false)

  @doc "The Cloudflare Access team domain and application audience tag when both are set, so Access signs people in."
  def cloudflare_access do
    config = Application.get_env(:rail, :cloudflare_access, [])

    if config[:team_domain] && config[:aud], do: %{team_domain: config[:team_domain], aud: config[:aud]}
  end

  @doc "The Cloudflare Access team domain and the sandbox socket's audience tag when both are set."
  def sandbox_access do
    config = Application.get_env(:rail, :cloudflare_access, [])

    if config[:team_domain] && config[:sandbox_aud], do: %{team_domain: config[:team_domain], aud: config[:sandbox_aud]}
  end

  defp browser(key, default), do: :rail |> Application.get_env(:browser, []) |> Keyword.get(key, default)

  defp sandbox(key, default), do: :rail |> Application.get_env(:sandbox, []) |> Keyword.get(key, default)
end
