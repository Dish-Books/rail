defmodule Rail.Tools.Utils.EnsureBrowserHost do
  @moduledoc """
  Says where to reach the Chrome a task's browsers live in: a container in the task's own pod, beside its runner, so
  it sees the task's app on localhost and nothing of anyone else's, and the agent's scripts dial it there too. It
  starts with the pod and goes with it. Rail reaches it through `Rail.Tools.DevtoolsBridge`, over the sandbox's
  socket.

  Each of an agent's browsers is a context and a tab of its own.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools.DevtoolsBridge
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.Sandbox

  @ready_timeout_ms 15_000
  @poll_interval_ms 100

  @doc """
  Returns `{:ok, %{url: url, port: port}}` once the task's Chrome answers: `url` is its browser-level websocket as Rail
  reaches it, and `port` the one an agent's own scripts dial on their loopback.

  `opts` takes `:task`, whose pod's Chrome it is, `:ready_timeout_ms` for how long a Chrome that is still coming up
  gets to answer, and `start: false` to only ask: `{:error, :down}` when it does not answer at once. A task with no
  running sandbox has none.
  """
  def ensure_browser_host(opts \\ []) do
    %Task{id: task_id} = Keyword.fetch!(opts, :task)
    start? = Keyword.get(opts, :start, true)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :ready_timeout_ms, @ready_timeout_ms)

    sandbox =
      Repo.one(from s in Sandbox, where: s.task_id == ^task_id and s.kind == :task and s.status == :running, limit: 1)

    with %Sandbox{} <- sandbox || {:error, :down},
         {:ok, port} <- DevtoolsBridge.ensure(sandbox.id, KubeEngine.devtools_port()),
         {:ok, path} <- browser_path(port, deadline, start?) do
      {:ok, %{url: "ws://127.0.0.1:#{port}#{path}", port: KubeEngine.devtools_port()}}
    end
  end

  # Chrome says its browser websocket's path over HTTP, which the bridge carries like the websocket itself.
  defp browser_path(port, deadline, start?) do
    request = [url: "http://127.0.0.1:#{port}/json/version", retry: false, receive_timeout: 2_000]

    case Req.request(request ++ Keyword.get(Application.get_env(:rail, :devtools, []), :req_options, [])) do
      {:ok, %{status: 200, body: %{"webSocketDebuggerUrl" => url}}} ->
        {:ok, URI.parse(url).path}

      _not_yet ->
        cond do
          not start? -> {:error, :down}
          System.monotonic_time(:millisecond) < deadline -> retry(port, deadline)
          true -> {:error, :devtools_never_answered}
        end
    end
  end

  defp retry(port, deadline) do
    Process.sleep(@poll_interval_ms)
    browser_path(port, deadline, true)
  end
end
