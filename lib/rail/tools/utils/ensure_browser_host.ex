defmodule Rail.Tools.Utils.EnsureBrowserHost do
  @moduledoc """
  Makes sure the Chrome a task's browsers live in is up, and says where to reach it.

  Under Docker it is the task's own: a Chrome container in its sandbox's network namespace, so it sees the task's app
  on localhost and nothing of anyone else's, and the agent's scripts dial it there too. Rail reaches it through
  `Rail.Tools.DevtoolsBridge`, over the sandbox's socket. It stops with the sandbox's container. On a k8s host it is an
  ephemeral container added to the sandbox's pod, which shares the pod's loopback the same way and goes with it.

  Beside Rail it is one Chrome for every task, a detached process that outlives Rail. Its profile lives under
  `Rail.browser_root/0`, which is how it is found again: Chrome writes the port it took and its own websocket path
  into `DevToolsActivePort` once it is listening. Starting it is serialised across the cluster.

  Either way, each of an agent's browsers is a context and a tab of its own.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.DevtoolsBridge
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.Sandbox

  @chrome_candidates [
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/usr/bin/google-chrome",
    "/usr/bin/chromium",
    "/usr/bin/chromium-browser"
  ]

  # Where a sandbox's Chrome listens, on the sandbox's own loopback.
  @devtools_port 9222
  @gib 1024 ** 3
  @ready_timeout_ms 15_000
  @launch_attempts 2
  @poll_interval_ms 100

  @doc """
  Returns `{:ok, %{url: url, port: port}}`, starting the Chrome if it is not answering: `url` is its browser-level
  websocket as Rail reaches it, and `port` the one an agent's own scripts dial on their loopback.

  `opts` takes `:task`, whose sandbox's Chrome it is under Docker, `:ready_timeout_ms` for how long a Chrome that was
  just started gets to answer, and `start: false` to only ask: `{:error, :down}` rather than a Chrome started just to
  be told something about the tabs it does not have. Under Docker a task with no running sandbox has none.
  """
  def ensure_browser_host(opts \\ []) do
    case Rail.sandbox_runtime() do
      :docker ->
        sandbox_host(Keyword.fetch!(opts, :task), opts)

      :local ->
        :global.trans({:rail_browser_host, self()}, fn ->
          case {answering(), Keyword.get(opts, :start, true)} do
            {{:ok, host}, _start} -> {:ok, host}
            {:down, false} -> {:error, :down}
            {:down, true} -> start_local(opts, @launch_attempts)
          end
        end)
    end
  end

  defp sandbox_host(%Task{id: task_id} = task, opts) do
    start? = Keyword.get(opts, :start, true)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :ready_timeout_ms, @ready_timeout_ms)

    sandbox =
      Repo.one(
        from s in Sandbox,
          where: s.task_id == ^task_id and s.kind == :task and s.engine in [:docker, :k8s] and s.status == :running
      )

    with %Sandbox{} <- sandbox || {:error, :down},
         :ok <- :global.trans({:rail_browser_host, sandbox.id}, fn -> chrome(sandbox, task, start?) end),
         {:ok, port} <- DevtoolsBridge.ensure(sandbox.id, @devtools_port),
         {:ok, path} <- browser_path(port, deadline, start?) do
      {:ok, %{url: "ws://127.0.0.1:#{port}#{path}", port: @devtools_port}}
    end
  end

  # The sandbox's own Chrome, in its network namespace, from Rail's image, which has Chrome whatever the project's has.
  defp chrome(%Sandbox{engine: :k8s} = sandbox, %Task{} = task, start?),
    do: KubeEngine.browser(sandbox, task, start?, ["chromium" | chrome_args("/tmp/rail-browser", @devtools_port)])

  defp chrome(%Sandbox{} = sandbox, %Task{} = task, start?) do
    name = "rail-#{sandbox.id}-browser"

    case Docker.inspect_container(name) do
      {:ok, %{"State" => %{"Running" => true}}} ->
        :ok

      {:ok, %{"Id" => id}} when start? ->
        with {:ok, _started} <- Docker.start_container(id), do: :ok

      {:error, {:docker_api_error, 404, _body}} when start? ->
        with {:ok, %{"Id" => id}} <- Docker.create_sidecar(name, sandbox.id, container(sandbox, task)),
             {:ok, _started} <- Docker.start_container(id),
             do: :ok

      {:ok, _stopped} ->
        {:error, :down}

      {:error, {:docker_api_error, 404, _body}} ->
        {:error, :down}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Its CPUs are a share rather than a cap, the way a sandbox's are: Chrome renders and JPEG-encodes every screencast
  # frame in software, and held to a reservation the stream falls seconds behind. It reads the sandbox's scratch
  # folder, so a page an agent wrote there, such as a design, opens from its path.
  defp container(%Sandbox{container_id: container_id} = sandbox, %Task{scratch_path: scratch}) do
    %{
      "Image" => Rail.sandbox_image(),
      "Cmd" => ["chromium" | chrome_args("/tmp/rail-browser", @devtools_port)],
      "User" => "1000:1000",
      "HostConfig" => %{
        "NetworkMode" => "container:#{container_id}",
        "Mounts" => [
          %{"Type" => "volume", "Source" => Sandbox.scratch_volume(sandbox), "Target" => scratch, "ReadOnly" => true}
        ],
        "CpuShares" => Rail.browser_cpus() * 1024,
        "OomScoreAdj" => 500,
        "ShmSize" => Rail.browser_shm_size_gb() * @gib,
        "Init" => true
      }
    }
  end

  # Chrome says its browser websocket's path over HTTP, which the bridge carries like the websocket itself.
  defp browser_path(port, deadline, start?) do
    request = [url: "http://127.0.0.1:#{port}/json/version", retry: false, receive_timeout: 2_000]

    case Req.request(request ++ Keyword.get(Application.get_env(:rail, :devtools, []), :req_options, [])) do
      {:ok, %{status: 200, body: %{"webSocketDebuggerUrl" => url}}} ->
        {:ok, URI.parse(url).path}

      _not_yet ->
        if start? and System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@poll_interval_ms)
          browser_path(port, deadline, start?)
        else
          {:error, :devtools_never_answered}
        end
    end
  end

  defp profile, do: Path.join(Rail.browser_root(), "profile")
  defp log_path, do: Path.join(Rail.browser_root(), "chrome.log")

  defp answering do
    with {:ok, contents} <- File.read(Path.join(profile(), "DevToolsActivePort")),
         [port, path] <- contents |> String.trim() |> String.split("\n"),
         {port, ""} <- Integer.parse(port),
         {:ok, socket} <- :gen_tcp.connect(~c"127.0.0.1", port, [], 1_000) do
      :gen_tcp.close(socket)
      {:ok, %{url: "ws://127.0.0.1:#{port}#{path}", port: port}}
    else
      _down -> :down
    end
  end

  # A Chrome that did not exit cleanly leaves its `SingletonLock`, and the next
  # one refuses the profile rather than risk it - so the locks go, and the stale
  # address with them, before anything starts.
  defp clear_profile do
    File.mkdir_p!(profile())
    File.rm(Path.join(profile(), "DevToolsActivePort"))
    for lock <- Path.wildcard(Path.join(profile(), "Singleton*")), do: File.rm(lock)
  end

  # Chrome now and then hangs before it listens, a forked child stuck on a lock it
  # inherited, so one that never answers is killed with its children and started again.
  defp start_local(opts, attempts_left) do
    clear_profile()
    File.rm(log_path())

    with {:ok, executable} <- executable(),
         {:ok, _port, os_pid} <-
           Tools.spawn_os_process(executable, chrome_args(profile(), 0), stdout_path: log_path(), stderr_path: log_path()) do
      case await(opts) do
        {:ok, host} ->
          {:ok, host}

        {:error, _never_answered} when attempts_left > 1 ->
          Tools.terminate_os_process(os_pid, group: true)
          start_local(opts, attempts_left - 1)

        {:error, reason} ->
          Tools.terminate_os_process(os_pid, group: true)
          {:error, reason}
      end
    end
  end

  # Every flag here is about making the browser Rail's rather than the machine's:
  # its own profile, no first-run interruptions, nothing throttled because no
  # window is in front, and nothing shared with a Chrome a human has open.
  # Beside Rail, Chrome picks the port and writes it into the profile, so it can never collide with a Chrome somebody
  # else started on the usual one; in a sandbox's namespace the port is its own.
  defp chrome_args(profile, port) do
    [
      "--headless=new",
      "--remote-debugging-port=#{port}",
      "--remote-allow-origins=*",
      "--user-data-dir=#{profile}",
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-background-timer-throttling",
      "--disable-renderer-backgrounding",
      "--disable-backgrounding-occluded-windows",
      "--disable-gpu",
      # A container has no user namespaces for Chrome's sandbox, and it only opens our own apps.
      "--no-sandbox",
      "about:blank"
    ]
  end

  defp executable do
    case Enum.find(@chrome_candidates, &File.exists?/1) do
      path when is_binary(path) -> {:ok, path}
      nil -> {:error, :chrome_not_found}
    end
  end

  defp await(opts) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :ready_timeout_ms, @ready_timeout_ms)
    poll(deadline)
  end

  defp poll(deadline) do
    case answering() do
      {:ok, host} ->
        {:ok, host}

      :down ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@poll_interval_ms)
          poll(deadline)
        else
          {:error, {:devtools_never_answered, last_words()}}
        end
    end
  end

  # Chrome's log says why it never came up: a file in the browser's root.
  defp last_words do
    case File.read(log_path()) do
      {:ok, log} -> log |> String.split("\n", trim: true) |> Enum.take(-20) |> Enum.join("\n")
      {:error, reason} -> "chrome.log unreadable: #{reason}"
    end
  end
end
