defmodule Rail.Tools.Actions.ListBrowserContextsTest do
  # The task's Chrome is in its pod: what it says of itself over HTTP is answered with `Req.Test`, and what it holds
  # by `Rail.Tools.Browser`'s stand-in.
  use Rail.DataCase, async: true

  alias Rail.Tools
  alias Rail.Tools.Browser
  alias Rail.Tools.DevtoolsBridge
  alias Rail.Tools.Schemas.Sandbox

  setup %{project: project} do
    {:ok, issue} = Rail.Issues.create_issue(system_scope(), project, %{title: "Contexts", description: "x"})
    {:ok, task} = Rail.Pipeline.create_task(issue, :review)

    sandbox =
      Repo.insert!(%Sandbox{
        task_id: task.id,
        image: "app:1",
        volume: "rail-contexts",
        status: :running,
        container_id: "p"
      })

    on_exit(fn -> DevtoolsBridge.stop(sandbox.id) end)

    Req.Test.stub(DevtoolsBridge, fn conn ->
      Req.Test.json(conn, %{"webSocketDebuggerUrl" => "ws://127.0.0.1:9222/devtools/browser/b-1"})
    end)

    {:ok, connection} = Agent.start_link(fn -> nil end)
    %{connection: connection, task: task}
  end

  test "lists the contexts the task's Chrome holds", %{connection: connection, task: task} do
    expect(Browser, :start_link, fn [url: "ws://127.0.0.1:" <> _bridge] -> {:ok, connection} end)

    expect(Browser, :call, fn ^connection, "Target.getBrowserContexts", %{} ->
      {:ok, %{"browserContextIds" => ["CTX-1", "CTX-2"]}}
    end)

    contexts = MapSet.new(["CTX-1", "CTX-2"])
    assert {:ok, ^contexts} = Tools.list_browser_contexts(task)
    refute Process.alive?(connection)
  end

  # Not knowing is not the same as holding nothing: a row settled on a Chrome that
  # was only busy would leave its tab open with nobody to close it.
  test "a Chrome that does not answer is unknown rather than empty", %{task: task} do
    expect(Browser, :start_link, fn _opts -> {:error, :econnrefused} end)
    assert Tools.list_browser_contexts(task) == :unknown
  end

  test "a Chrome that refuses the question is unknown too", %{connection: connection, task: task} do
    expect(Browser, :start_link, fn _opts -> {:ok, connection} end)
    expect(Browser, :call, fn ^connection, "Target.getBrowserContexts", _params -> {:error, "Not allowed"} end)

    assert Tools.list_browser_contexts(task) == :unknown
  end

  test "a task whose sandbox is not running has no Chrome to ask", %{task: task} do
    Repo.update_all(from(s in Sandbox, where: s.task_id == ^task.id), set: [status: :stopped])
    reject(Browser, :start_link, 1)

    assert Tools.list_browser_contexts(task) == :unknown
  end
end
