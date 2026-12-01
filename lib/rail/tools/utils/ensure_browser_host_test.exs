defmodule Rail.Tools.Utils.EnsureBrowserHostTest do
  # A task's Chrome is a container in its pod, which Rail reaches through the bridge over the sandbox's socket; what it
  # says of itself over HTTP is answered with `Req.Test`.
  use Rail.DataCase, async: true

  import Rail.Tools.Utils.EnsureBrowserHost

  alias Rail.Tools.DevtoolsBridge
  alias Rail.Tools.Schemas.Sandbox

  setup %{project: project} do
    {:ok, issue} = Rail.Issues.create_issue(system_scope(), project, %{title: "Browser", description: "x"})
    {:ok, task} = Rail.Pipeline.create_task(issue, :plan)

    sandbox =
      Repo.insert!(%Sandbox{
        task_id: task.id,
        image: "registry.test/app:1",
        volume: "rail-v-browser",
        status: :running,
        container_id: "rail-v-browser-x1"
      })

    on_exit(fn -> DevtoolsBridge.stop(sandbox.id) end)
    %{sandbox: sandbox, task: task}
  end

  test "a task's Chrome is reached through its sandbox's bridge, and its scripts dial it on their loopback", %{
    sandbox: sandbox,
    task: task
  } do
    Req.Test.expect(DevtoolsBridge, fn conn ->
      assert conn.request_path == "/json/version"
      Req.Test.json(conn, %{"webSocketDebuggerUrl" => "ws://127.0.0.1:9222/devtools/browser/b-1"})
    end)

    assert {:ok, bridge} = DevtoolsBridge.ensure(sandbox.id, 9222)
    url = "ws://127.0.0.1:#{bridge}/devtools/browser/b-1"
    assert {:ok, %{url: ^url, port: 9222}} = ensure_browser_host(task: task)
  end

  test "a Chrome still coming up is waited on until it answers", %{task: task} do
    Req.Test.expect(DevtoolsBridge, &Plug.Conn.send_resp(&1, 502, ""))

    Req.Test.expect(DevtoolsBridge, fn conn ->
      Req.Test.json(conn, %{"webSocketDebuggerUrl" => "ws://127.0.0.1:9222/devtools/browser/b-2"})
    end)

    assert {:ok, %{url: "ws://127.0.0.1:" <> url}} = ensure_browser_host(task: task)
    assert String.ends_with?(url, "/devtools/browser/b-2")
  end

  test "a Chrome that never answers says so", %{task: task} do
    Req.Test.stub(DevtoolsBridge, &Plug.Conn.send_resp(&1, 502, ""))
    assert {:error, :devtools_never_answered} = ensure_browser_host(task: task, ready_timeout_ms: 0)
  end

  test "asked only, a Chrome that does not answer at once is down", %{task: task} do
    Req.Test.expect(DevtoolsBridge, &Plug.Conn.send_resp(&1, 502, ""))
    assert {:error, :down} = ensure_browser_host(task: task, start: false)
  end

  test "a task whose sandbox is not running has no Chrome", %{sandbox: sandbox, task: task} do
    for status <- [:starting, :stopped] do
      Repo.update!(Sandbox.changeset(sandbox, %{status: status}))
      assert {:error, :down} = ensure_browser_host(task: task)
    end
  end
end
