defmodule Rail do
  @moduledoc """
  Rail's own settings, each read when asked, in one place a test can stub for
  itself without changing them for the tests beside it.
  """

  @doc "Where a sandbox's runner dials Rail's socket: the socket's own listener, through its Service in the cluster."
  def sandbox_url, do: sandbox(:url, "ws://localhost:4001/sandbox/socket")

  @doc "The port where Rail serves `/sandbox/socket` and nothing else."
  def sandbox_listen_port, do: sandbox(:listen_port, 4001)

  @doc """
  The addresses the socket's own listener serves `/sandbox/socket` on: `0.0.0.0` in Rail's pod, where sandbox pods
  dial it through a Service. None by default, which leaves only the endpoint's own `/sandbox/socket`.
  """
  def sandbox_listen_addresses, do: sandbox(:listen_addresses, [])

  @doc "Where Rail's design kit is built, which a design turn in a sandbox gets a copy of."
  def design_kit_dir, do: Application.app_dir(:rail, "priv/static/design-kit")

  @doc "How long a sandbox's pod may be stuck before its sandbox fails to start, in milliseconds."
  def k8s_ready_ms, do: sandbox(:k8s_ready_ms, 180_000)

  @doc "The CIDRs, such as `10.0.0.0/8`, a host or runner may reach the sandbox sockets from without Cloudflare."
  def private_networks, do: sandbox(:private_networks, [])

  @doc "How long a sandbox's pod stays up with nothing running, in minutes, before it is stopped."
  def sandbox_idle_seconds, do: sandbox(:idle_seconds, 30)

  @doc "How long a pass's pod has to connect before the pass gives up, in milliseconds."
  def pass_ready_ms, do: sandbox(:pass_ready_ms, 180_000)

  @doc """
  The cluster a sandbox's pod runs in (`RAIL_K8S_*`):

  - `namespace`, where every sandbox's pod and claim are
  - `storage_class`, the claims' class, or nil for the cluster's default
  - `disk_gb`, each task's claim
  - `node_selector` and `tolerations`, which nodes a pod may run on
  - `browser_image`, the Chrome each task's pod runs beside it, and `browser_command`, its Chrome binary, run as is
    so DevTools listens on the pod's loopback alone
  - `seed_checkout`, where a project's image keeps its checkout of the default branch
  - `shm_size_gb`, the memory-backed `/dev/shm` each pod gets, which Chrome renders through
  """
  def k8s do
    config = Application.get_env(:rail, :k8s, [])

    %{
      namespace: Keyword.get(config, :namespace, "rail-sandboxes"),
      storage_class: Keyword.get(config, :storage_class),
      disk_gb: Keyword.get(config, :disk_gb, 20),
      node_selector: Keyword.get(config, :node_selector, %{}),
      tolerations: Keyword.get(config, :tolerations, []),
      browser_image: Keyword.get(config, :browser_image, "chromedp/headless-shell:latest"),
      browser_command: Keyword.get(config, :browser_command, "/headless-shell/headless-shell"),
      seed_checkout: Keyword.get(config, :seed_checkout, "/workspace"),
      shm_size_gb: Keyword.get(config, :shm_size_gb, 2)
    }
  end

  @doc "The browsers one task may hold open at once; an agent asking for one beyond it waits for another to close."
  def browser_max_per_task, do: browser(:max_per_task, 6)

  @doc "How long an agent waits for one of its task's browsers to close before it is refused one, in milliseconds."
  def browser_slot_wait_ms, do: browser(:slot_wait_ms, to_timeout(minute: 10))

  @doc "Whether Rail adopts in-flight processes as it boots."
  def adopt_on_boot?, do: Application.get_env(:rail, :adopt_on_boot, true)

  @doc "When this BEAM booted. Rail runs on one node, so work claimed before it died with the last one."
  def booted_at do
    {up_ms, _since_last_call} = :erlang.statistics(:wall_clock)
    DateTime.add(DateTime.utc_now(), -up_ms, :millisecond)
  end

  @doc """
  The folder on Rail's disk that holds only what Rail can rebuild (`RAIL_CACHE_ROOT`): `projects/<id>` for each
  project's clone, `tasks` for task repositories, and `scratch` for scratch folders.
  """
  def cache_root, do: Application.get_env(:rail, :cache_root) || Path.join(File.cwd!(), "output")

  @doc "Where scratch directories live, outside any repository."
  def scratch_root, do: Path.join(cache_root(), "scratch")

  @doc "Where each task's own repository lives on Rail's disk."
  def tasks_root, do: Path.join(cache_root(), "tasks")

  @doc "Where each project's clone lives on Rail's disk, cloned again from GitHub whenever it is missing."
  def projects_root, do: Path.join(cache_root(), "projects")

  @doc "Where Rail clones a project's `github_repo` from, as `<url>/<owner>/<name>.git`."
  def github_git_url, do: Application.get_env(:rail, :github_git_url, "https://github.com")

  @doc "How long, in milliseconds, a task's checkout counts as synced into its repository after a sync starts."
  def checkout_sync_ms, do: Application.get_env(:rail, :checkout_sync_ms, 2_000)

  @doc "Whether Goth runs, so Rail can reach Google for embeddings, speech and storage."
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
