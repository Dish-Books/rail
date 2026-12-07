defmodule Rail.Tools.BrowserSessionTest do
  use Rail.DataCase, async: false

  import Ecto.Query
  import Rail.Tools.Utils.EnsureBrowserHost

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Tools
  alias Rail.Tools.Browser
  alias Rail.Tools.BrowserSession
  alias Rail.Tools.DevtoolsBridge
  alias Rail.Tools.RunnerRegistry
  alias Rail.Tools.Schemas.BrowserSession, as: Session
  alias Rail.Tools.Schemas.Sandbox

  @moduletag :browser

  setup_all do
    chrome =
      Enum.find(
        [
          "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
          "/Applications/Chromium.app/Contents/MacOS/Chromium",
          "/usr/bin/google-chrome",
          "/usr/bin/chromium",
          "/usr/bin/chromium-browser"
        ],
        &File.exists?/1
      )

    if chrome do
      profile = Path.join(System.tmp_dir!(), "browser-session-#{System.unique_integer([:positive])}")
      File.mkdir_p!(profile)

      args = [
        "--headless=new",
        "--remote-debugging-port=0",
        "--remote-allow-origins=*",
        "--user-data-dir=#{profile}",
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-background-timer-throttling",
        "--disable-renderer-backgrounding",
        "--disable-backgrounding-occluded-windows",
        "--disable-gpu",
        "--no-sandbox",
        "about:blank"
      ]

      port = Port.open({:spawn_executable, chrome}, [:binary, :stderr_to_stdout, args: args])
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      on_exit(fn -> System.cmd("kill", ["#{os_pid}"], stderr_to_stdout: true, env: []) end)

      active = Path.join(profile, "DevToolsActivePort")
      eventually(fn -> assert [_port, _path] = active |> File.read!() |> String.split("\n", trim: true) end, 60_000)
      [chrome_port, path] = active |> File.read!() |> String.split("\n", trim: true)

      %{chrome_port: String.to_integer(chrome_port), chrome_path: path}
    else
      case Req.get("http://127.0.0.1:9222/json/version", adapter: Req.Finch, retry: false) do
        {:ok, %{status: 200, body: %{"webSocketDebuggerUrl" => url}}} ->
          %URI{port: chrome_port, path: path} = URI.parse(url)
          %{chrome_port: chrome_port, chrome_path: path}

        _unreachable ->
          flunk("These tests need Google Chrome or Chromium, or a task pod's Chrome on port 9222")
      end
    end
  end

  setup %{project: project, chrome_port: chrome_port, chrome_path: chrome_path} = context do
    scope = system_scope()

    {:ok, issue} = Issues.create_issue(scope, project, %{origin: :form, title: "Issue", description: "Browser Session"})
    {:ok, task} = Pipeline.create_task(issue, :review)

    File.mkdir_p!(task.scratch_path)

    page = """
    <!doctype html><title>Bill</title>
    <form>
      <label for="amount">Amount</label><input id="amount" type="text">
      <select id="currency"><option value="usd">USD</option><option value="eur">EUR</option></select>
      <button type="button" id="save">Save</button>
    </form>
    """

    Req.Test.set_req_test_to_shared(context)
    Req.Test.stub(DevtoolsBridge, &Req.Test.json(&1, %{"webSocketDebuggerUrl" => "ws://127.0.0.1:9222#{chrome_path}"}))

    relay = fn relay, chans ->
      receive do
        {:open_devtools, from, ref, handler, 9222} ->
          {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", chrome_port, [:binary, active: true])
          ch = System.unique_integer([:positive])
          send(from, {ref, {:ok, self(), ch}})
          relay.(relay, Map.put(chans, ch, {socket, handler}))

        {:devtools_send, ch, bytes} ->
          with {socket, _handler} <- chans[ch], do: :gen_tcp.send(socket, bytes)
          relay.(relay, chans)

        {:devtools_close, ch} ->
          with {socket, _handler} <- chans[ch], do: :gen_tcp.close(socket)
          relay.(relay, Map.delete(chans, ch))

        {:tcp, socket, bytes} ->
          for {ch, {^socket, handler}} <- chans, do: send(handler, {:devtools_data, ch, bytes})
          relay.(relay, chans)

        {:tcp_closed, socket} ->
          for {ch, {^socket, handler}} <- chans, do: send(handler, {:devtools_closed, ch})
          relay.(relay, Map.reject(chans, &match?({_ch, {^socket, _handler}}, &1)))
      end
    end

    runner = fn %{id: task_id} ->
      sandbox =
        Repo.insert!(%Sandbox{
          task_id: task_id,
          image: "app:1",
          volume: "rail-#{task_id}",
          status: :running,
          container_id: "p"
        })

      test = self()

      pid =
        spawn(fn ->
          {:ok, _owner} = Registry.register(RunnerRegistry, sandbox.id, nil)
          send(test, :runner_up)
          relay.(relay, %{})
        end)

      assert_receive :runner_up
      on_exit(fn -> Process.exit(pid, :kill) end)
      on_exit(fn -> DevtoolsBridge.stop(sandbox.id) end)
      sandbox
    end

    sandbox = runner.(task)

    on_exit(fn ->
      case Tools.get_browser_session(task, "qa") do
        pid when is_pid(pid) -> GenServer.stop(pid, :normal, 10_000)
        nil -> :ok
      end

      File.rm_rf(task.scratch_path)
    end)

    %{
      task: task,
      page: "data:text/html;base64,#{Base.encode64(page)}",
      project: project,
      runner: runner,
      sandbox: sandbox
    }
  end

  test "drives a tab in the task's Chrome and records where it is", %{task: task, page: page} do
    assert {:ok, session} = Tools.start_browser_session(task, "qa")

    assert %Session{status: :running, debug_port: port, browser_context_id: context, target_id: target} =
             Repo.get_by!(Session, task_id: task.id)

    assert is_integer(port)
    assert context =~ ~r/^[0-9A-F]{32}$/
    page_url = "ws://127.0.0.1:#{port}/devtools/page/#{target}"
    assert %{page_url: ^page_url, browser_context_id: ^context} = BrowserSession.details(session)

    assert {:ok, _navigated} = BrowserSession.call(session, "Page.navigate", %{url: page})

    eventually(fn ->
      assert {:ok, %{"result" => %{"value" => "Bill"}}} =
               BrowserSession.call(session, "Runtime.evaluate", %{expression: "document.title", returnByValue: true})
    end)
  end

  test "the tab is the size Rail asked for", %{task: task, page: page} do
    {:ok, session} = Tools.start_browser_session(task, "qa")
    {:ok, _navigated} = BrowserSession.call(session, "Page.navigate", %{url: page})

    assert {:ok, %{"result" => %{"value" => [1920, 1080]}}} =
             BrowserSession.call(session, "Runtime.evaluate", %{
               expression: "[innerWidth, innerHeight]",
               returnByValue: true
             })
  end

  test "the tab stays the size Rail asked for after the agent's connection resizes it and goes", %{
    sandbox: sandbox,
    task: task,
    page: page
  } do
    {:ok, session} = Tools.start_browser_session(task, "qa")
    {:ok, _navigated} = BrowserSession.call(session, "Page.navigate", %{url: page})
    %{page_url: page_url} = BrowserSession.details(session)

    {:ok, bridge} = DevtoolsBridge.ensure(sandbox.id, 9222)
    {:ok, agent} = Browser.start_link(url: String.replace(page_url, ":9222/", ":#{bridge}/"))
    narrow = %{width: 390, height: 844, deviceScaleFactor: 1, mobile: true}
    {:ok, _narrow} = Browser.call(agent, "Emulation.setDeviceMetricsOverride", narrow)
    wide = %{width: 1920, height: 1080, deviceScaleFactor: 1, mobile: false}
    {:ok, _wide} = Browser.call(agent, "Emulation.setDeviceMetricsOverride", wide)
    :ok = GenServer.stop(agent, :normal)

    eventually(fn ->
      assert {:ok, %{"cssVisualViewport" => %{"clientWidth" => 1920, "clientHeight" => 1080}}} =
               BrowserSession.call(session, "Page.getLayoutMetrics")
    end)
  end

  test "asking twice gets the tab that is already open", %{task: task} do
    assert {:ok, session} = Tools.start_browser_session(task, "qa")
    assert {:ok, ^session} = Tools.start_browser_session(task, "qa")
  end

  test "two tasks' browsers share nothing", %{task: task, project: project, runner: runner} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Other"})
    {:ok, other} = Pipeline.create_task(issue, :review)
    _sandbox = runner.(other)

    on_exit(fn ->
      case Tools.get_browser_session(other, "qa") do
        pid when is_pid(pid) -> GenServer.stop(pid, :normal, 10_000)
        nil -> :ok
      end
    end)

    {:ok, _mine} = Tools.start_browser_session(task, "qa")
    {:ok, _theirs} = Tools.start_browser_session(other, "qa")

    mine = Repo.get_by!(Session, task_id: task.id)
    theirs = Repo.get_by!(Session, task_id: other.id)

    assert mine.debug_port == 9222
    assert mine.browser_context_id != theirs.browser_context_id
  end

  test "two names on one task get two contexts and two frame streams", %{task: task, page: page} do
    on_exit(fn ->
      case Tools.get_browser_session(task, "explorer 2") do
        pid when is_pid(pid) -> GenServer.stop(pid, :normal, 10_000)
        nil -> :ok
      end
    end)

    Phoenix.PubSub.subscribe(Rail.PubSub, "browser:#{task.id}:explorer 2")

    {:ok, qa} = Tools.start_browser_session(task, "qa")
    {:ok, explorer} = Tools.start_browser_session(task, "explorer 2")

    assert qa != explorer
    assert Tools.get_browser_session(task, "explorer 2") == explorer

    assert [%Session{name: "explorer 2", browser_context_id: theirs}, %Session{name: "qa", browser_context_id: mine}] =
             Repo.all(from s in Session, where: s.task_id == ^task.id, order_by: s.name)

    assert mine != theirs

    {:ok, _navigated} = BrowserSession.call(explorer, "Page.navigate", %{url: page})
    assert_receive {:browser_frame, _task_id, _name, _data}, 10_000

    eventually(fn -> assert Tools.get_browser_url(task, "explorer 2") == page end)
    assert Tools.get_browser_url(task, "qa") in [nil, "about:blank"]
  end

  test "a tab signed in keeps its account when Rail restarts", %{task: task, page: page} do
    {:ok, session} = Tools.start_browser_session(task, "qa")
    assert %{signed_in?: false, account: nil} = BrowserSession.details(session)

    assert :ok = BrowserSession.sign_in(session, page, "explorer-1@rail.test")
    eventually(fn -> assert BrowserSession.where(session) == page end)
    assert %Session{account: "explorer-1@rail.test"} = Repo.get_by!(Session, task_id: task.id)

    :ok = GenServer.stop(session, :shutdown, 10_000)

    {:ok, again} = Tools.start_browser_session(task, "qa")
    assert %{signed_in?: true, account: "explorer-1@rail.test"} = BrowserSession.details(again)
  end

  test "a tab left bare is settled with nobody signed in", %{task: task} do
    {:ok, session} = Tools.start_browser_session(task, "qa")

    assert :ok = BrowserSession.sign_in(session, nil, nil)
    assert %{signed_in?: true, account: nil} = BrowserSession.details(session)
    assert Tools.get_browser_url(task, "qa") in [nil, "about:blank"]
  end

  test "a link Chrome will not open leaves the tab to sign in again", %{task: task} do
    {:ok, session} = Tools.start_browser_session(task, "qa")

    assert {:error, _refused} = BrowserSession.sign_in(session, "not a url", "a@rail.test")
    assert %{signed_in?: false} = BrowserSession.details(session)
  end

  test "asking only for a browser the task has opens nothing for a name it has none under", %{task: task} do
    assert {:error, :no_browser} = Tools.start_browser_session(task, "Explorer 1", existing: true)
    assert Repo.all(from s in Session, where: s.task_id == ^task.id) == []

    {:ok, session} = Tools.start_browser_session(task, "explorer 1")
    :ok = GenServer.stop(session, :shutdown, 10_000)

    assert {:ok, again} = Tools.start_browser_session(task, "explorer 1", existing: true)
    assert again != session
    assert [%Session{name: "explorer 1", status: :running}] = Repo.all(from s in Session, where: s.task_id == ^task.id)
  end

  test "callers starting one new name at once all get the same browser", %{task: task} do
    test = self()

    started =
      1..8
      |> Enum.map(fn _caller ->
        Task.async(fn ->
          Ecto.Adapters.SQL.Sandbox.allow(Repo, test, self())
          Tools.start_browser_session(task, "qa")
        end)
      end)
      |> Task.await_many(60_000)

    assert [{:ok, session}] = Enum.uniq(started)
    assert is_pid(session)
    assert [%Session{status: :running}] = Repo.all(from s in Session, where: s.task_id == ^task.id)
  end

  test "a task deleted under the call raises rather than retrying", %{task: task} do
    Repo.delete!(task)

    assert_raise CaseClauseError, fn -> Tools.start_browser_session(task, "qa") end
  end

  test "a session that ends with Rail leaves its tab, and the next one attaches to it", %{task: task, page: page} do
    {:ok, session} = Tools.start_browser_session(task, "qa")
    {:ok, _navigated} = BrowserSession.call(session, "Page.navigate", %{url: page})
    eventually(fn -> assert BrowserSession.where(session) == page end)
    %Session{id: id, target_id: target} = Repo.get_by!(Session, task_id: task.id)

    :ok = GenServer.stop(session, :shutdown, 10_000)

    assert {:ok, again} = Tools.start_browser_session(task, "qa")
    assert again != session
    assert %Session{id: ^id, status: :running, target_id: ^target} = Repo.get_by!(Session, task_id: task.id)
    assert BrowserSession.where(again) == page
  end

  test "a tab that is not there any more is replaced", %{task: task} do
    {:ok, session} = Tools.start_browser_session(task, "qa")
    %Session{id: id, browser_context_id: context, target_id: target} = Repo.get_by!(Session, task_id: task.id)
    :ok = GenServer.stop(session, :shutdown, 10_000)

    {:ok, %{url: url}} = ensure_browser_host(task: task, start: false)
    {:ok, connection} = Browser.start_link(url: url)
    {:ok, _closed} = Browser.call(connection, "Target.disposeBrowserContext", %{browserContextId: context})
    GenServer.stop(connection)

    assert {:ok, _fresh} = Tools.start_browser_session(task, "qa")

    assert %Session{status: :finished} = Repo.get!(Session, id)

    assert %Session{target_id: fresh} =
             Repo.one!(from s in Session, where: s.task_id == ^task.id and s.status == :running)

    assert fresh != target
  end

  test "a caller that only wants the tab it had is told Chrome lost it", %{task: task} do
    {:ok, session} = Tools.start_browser_session(task, "explorer-1")
    %Session{id: id, browser_context_id: context} = Repo.get_by!(Session, task_id: task.id)
    :ok = GenServer.stop(session, :shutdown, 10_000)

    {:ok, %{url: url}} = ensure_browser_host(task: task, start: false)
    {:ok, connection} = Browser.start_link(url: url)
    {:ok, _closed} = Browser.call(connection, "Target.disposeBrowserContext", %{browserContextId: context})
    GenServer.stop(connection)

    assert {:error, :browser_restarted} = Tools.start_browser_session(task, "explorer-1", existing: true)
    assert %Session{status: :finished, ended_reason: :browser_gone} = Repo.get!(Session, id)
    assert {:error, :browser_restarted} = Tools.start_browser_session(task, "explorer-1", existing: true)

    assert {:ok, _fresh} = Tools.start_browser_session(task, "explorer-1")
    :ok = Tools.stop_browser_session(task)

    assert {:error, :no_browser} = Tools.start_browser_session(task, "explorer-1", existing: true)
  end

  test "a row that never got a tab is settled and a tab opened", %{task: task} do
    {:ok, %Session{id: stuck}} =
      %Session{}
      |> Session.changeset(%{task_id: task.id, name: "qa", status: :starting, started_at: DateTime.utc_now()})
      |> Repo.insert()

    assert {:ok, _session} = Tools.start_browser_session(task, "qa")

    assert %Session{status: :finished} = Repo.get!(Session, stuck)

    assert %Session{target_id: target} =
             Repo.one!(from s in Session, where: s.task_id == ^task.id and s.status == :running)

    assert byte_size(target) > 0
  end

  test "asking only for a tab the browser still has opens nothing when its tab is gone or never was", %{task: task} do
    {:ok, session} = Tools.start_browser_session(task, "qa")
    %Session{id: id, browser_context_id: context} = Repo.get_by!(Session, task_id: task.id)
    :ok = GenServer.stop(session, :shutdown, 10_000)

    {:ok, %{url: url}} = ensure_browser_host(task: task, start: false)
    {:ok, connection} = Browser.start_link(url: url)
    {:ok, _closed} = Browser.call(connection, "Target.disposeBrowserContext", %{browserContextId: context})
    GenServer.stop(connection)

    assert {:error, :browser_restarted} = Tools.start_browser_session(task, "qa", existing: true)
    assert %Session{status: :finished, ended_reason: :browser_gone} = Repo.get!(Session, id)

    {:ok, %Session{id: stuck}} =
      %Session{}
      |> Session.changeset(%{task_id: task.id, name: "qa", status: :starting, started_at: DateTime.utc_now()})
      |> Repo.insert()

    assert {:error, :no_browser} = Tools.start_browser_session(task, "qa", existing: true)
    assert %Session{status: :finished} = Repo.get!(Session, stuck)
    refute Repo.exists?(from s in Session, where: s.task_id == ^task.id and s.status != :finished)
  end

  test "a tab that cannot be reached for want of a browser keeps its row", %{sandbox: sandbox, task: task} do
    {:ok, %Session{id: id}} =
      %Session{}
      |> Session.changeset(%{task_id: task.id, name: "qa", status: :running, browser_context_id: "CTX", target_id: "TGT"})
      |> Repo.insert()

    Repo.update!(Sandbox.changeset(sandbox, %{status: :stopped}))

    assert {:error, {:browser_unavailable, :down}} = Tools.start_browser_session(task, "qa")
    assert %Session{status: :running} = Repo.get!(Session, id)
  end

  test "stopping closes the tab and its context", %{task: task} do
    {:ok, _session} = Tools.start_browser_session(task, "qa")
    %Session{id: id, target_id: target} = Repo.get_by!(Session, task_id: task.id)

    assert :ok = Tools.stop_browser_session(task)

    assert %Session{status: :finished, finished_at: %DateTime{}} = Repo.get(Session, id)
    assert Tools.get_browser_session(task, "qa") == nil

    {:ok, %{url: url}} = ensure_browser_host(task: task, start: false)
    {:ok, connection} = Browser.start_link(url: url)
    {:ok, %{"targetInfos" => targets}} = Browser.call(connection, "Target.getTargets", %{})
    GenServer.stop(connection)

    refute Enum.any?(targets, &(&1["targetId"] == target))
  end

  test "stopping closes every browser the task has, whatever its name", %{task: task} do
    {:ok, _qa} = Tools.start_browser_session(task, "qa")
    {:ok, explorer} = Tools.start_browser_session(task, "explorer 2")
    :ok = GenServer.stop(explorer, :shutdown, 10_000)

    assert :ok = Tools.stop_browser_session(task)

    assert [%Session{status: :finished}, %Session{status: :finished}] =
             Repo.all(from s in Session, where: s.task_id == ^task.id)

    assert Tools.get_browser_session(task, "qa") == nil
  end

  test "stopping one name closes that browser and leaves the task's others open", %{task: task} do
    {:ok, _first} = Tools.start_browser_session(task, "explorer-1")
    {:ok, second} = Tools.start_browser_session(task, "explorer-2")
    on_exit(fn -> if Process.alive?(second), do: GenServer.stop(second, :normal, 10_000) end)

    assert :ok = Tools.stop_browser_session(task, "explorer-1")

    assert Tools.get_browser_session(task, "explorer-1") == nil
    assert Tools.get_browser_session(task, "explorer-2") == second

    assert [
             %Session{name: "explorer-1", status: :finished, ended_reason: :closed},
             %Session{name: "explorer-2", status: :running}
           ] =
             Repo.all(from s in Session, where: s.task_id == ^task.id, order_by: s.name)
  end

  test "stopping closes a tab nothing is connected to", %{task: task} do
    {:ok, session} = Tools.start_browser_session(task, "qa")
    %Session{target_id: target} = Repo.get_by!(Session, task_id: task.id)
    :ok = GenServer.stop(session, :shutdown, 10_000)

    assert :ok = Tools.stop_browser_session(task)

    {:ok, %{url: url}} = ensure_browser_host(task: task, start: false)
    {:ok, connection} = Browser.start_link(url: url)
    {:ok, %{"targetInfos" => targets}} = Browser.call(connection, "Target.getTargets", %{})
    GenServer.stop(connection)

    refute Enum.any?(targets, &(&1["targetId"] == target))
  end

  test "says where the tab went", %{task: task, page: page} do
    {:ok, session} = Tools.start_browser_session(task, "qa")
    {:ok, _navigated} = BrowserSession.call(session, "Page.navigate", %{url: page})

    eventually(fn ->
      assert BrowserSession.where(session) == page
      assert Tools.get_browser_url(task, "qa") == page
    end)
  end

  test "stopping a task that has no browser is fine", %{task: task} do
    assert :ok = Tools.stop_browser_session(task)
  end

  test "broadcasts what the tab is looking at", %{task: task, page: page} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "browser:#{task.id}:qa")

    {:ok, session} = Tools.start_browser_session(task, "qa")
    {:ok, _navigated} = BrowserSession.call(session, "Page.navigate", %{url: page})

    assert_receive {:browser_frame, task_id, "qa", data}, 10_000
    assert task_id == task.id
    assert {:ok, <<0xFF, 0xD8, _rest::binary>>} = Base.decode64(data)

    assert Tools.get_browser_frame(task, "qa")
  end

  test "a click, key press, wheel and page change in the tab each go out as an action", %{
    sandbox: sandbox,
    task: task,
    page: page
  } do
    Phoenix.PubSub.subscribe(Rail.PubSub, "browser:#{task.id}:qa")
    {:ok, session} = Tools.start_browser_session(task, "qa")
    {:ok, _navigated} = BrowserSession.call(session, "Page.navigate", %{url: page})
    assert_receive {:browser_action, task_id, "qa", "navigate"}, 10_000
    assert task_id == task.id
    eventually(fn -> assert BrowserSession.where(session) == page end)

    %{page_url: page_url} = BrowserSession.details(session)
    {:ok, bridge} = DevtoolsBridge.ensure(sandbox.id, 9222)
    {:ok, agent} = Browser.start_link(url: String.replace(page_url, ":9222/", ":#{bridge}/"))
    on_exit(fn -> if Process.alive?(agent), do: GenServer.stop(agent, :normal) end)

    {:ok, _evaluated} =
      Browser.call(agent, "Runtime.evaluate", %{expression: "document.body.click(); window.__railAction('evil')"})

    for type <- ["mousePressed", "mouseReleased"] do
      {:ok, _clicked} =
        Browser.call(agent, "Input.dispatchMouseEvent", %{type: type, x: 600, y: 600, button: "left", clickCount: 1})
    end

    assert_receive {:browser_action, _task_id, "qa", "click"}, 5_000

    {:ok, _pressed} = Browser.call(agent, "Input.dispatchKeyEvent", %{type: "keyDown", key: "a", text: "a"})
    assert_receive {:browser_action, _task_id, "qa", "key"}, 5_000

    {:ok, _scrolled} =
      Browser.call(agent, "Input.dispatchMouseEvent", %{type: "mouseWheel", x: 20, y: 20, deltaX: 0, deltaY: 200})

    assert_receive {:browser_action, _task_id, "qa", "scroll"}, 5_000

    {:ok, _selected} =
      Browser.call(agent, "Runtime.evaluate", %{
        expression: """
        const el = document.querySelector('#currency')
        el.value = 'eur'
        el.dispatchEvent(new Event('input', {bubbles: true}))
        el.dispatchEvent(new Event('change', {bubbles: true}))
        window.__railAction?.('click')
        """
      })

    assert_receive {:browser_action, _task_id, "qa", "click"}, 5_000

    send(session, {:cdp_event, "Page.frameNavigated", %{"frame" => %{"url" => "about:blank", "parentId" => "main"}}})
    refute_receive {:browser_action, _task_id, "qa", _kind}, 500
  end

  test "a tab attached to again reports each action once", %{task: task, page: page} do
    {:ok, session} = Tools.start_browser_session(task, "qa")
    {:ok, _navigated} = BrowserSession.call(session, "Page.navigate", %{url: page})
    eventually(fn -> assert BrowserSession.where(session) == page end)
    :ok = GenServer.stop(session, :shutdown, 10_000)

    {:ok, again} = Tools.start_browser_session(task, "qa")
    Phoenix.PubSub.subscribe(Rail.PubSub, "browser:#{task.id}:qa")

    for type <- ["mousePressed", "mouseReleased"] do
      {:ok, _clicked} =
        BrowserSession.call(again, "Input.dispatchMouseEvent", %{
          type: type,
          x: 600,
          y: 600,
          button: "left",
          clickCount: 1
        })
    end

    assert_receive {:browser_action, _task_id, "qa", "click"}, 5_000
    refute_receive {:browser_action, _task_id, "qa", "click"}, 500
  end

  test "the last frame is the page as it settled, however quickly it got there", %{task: task} do
    page = """
    <!doctype html><body style="margin:0;background:rgb(255,0,0)"><script>
      setTimeout(() => {
        let shade = 0
        const flicker = setInterval(() => { document.body.style.background = `rgb(0,0,${++shade * 40})` }, 10)
        setTimeout(() => {
          clearInterval(flicker)
          document.body.style.background = 'rgb(0,160,0)'
          document.title = 'settled'
        }, 55)
      }, 1000)
    </script>
    """

    Phoenix.PubSub.subscribe(Rail.PubSub, "browser:#{task.id}:qa")
    {:ok, session} = Tools.start_browser_session(task, "qa")

    {:ok, _navigated} =
      BrowserSession.call(session, "Page.navigate", %{url: "data:text/html;base64,#{Base.encode64(page)}"})

    eventually(
      fn ->
        assert {:ok, %{"result" => %{"value" => "settled"}}} =
                 BrowserSession.call(session, "Runtime.evaluate", %{expression: "document.title", returnByValue: true})
      end,
      5_000
    )

    eventually(
      fn ->
        decode = """
        new Promise(resolve => {
          const image = new Image()
          image.onload = () => {
            const canvas = document.createElement('canvas')
            canvas.width = image.width
            canvas.height = image.height
            const context = canvas.getContext('2d')
            context.drawImage(image, 0, 0)
            resolve(Array.from(context.getImageData(image.width / 2, image.height / 2, 1, 1).data.slice(0, 3)))
          }
          image.src = 'data:image/jpeg;base64,#{Tools.get_browser_frame(task, "qa")}'
        })
        """

        assert {:ok, %{"result" => %{"value" => [red, green, blue]}}} =
                 BrowserSession.call(session, "Runtime.evaluate", %{
                   expression: decode,
                   awaitPromise: true,
                   returnByValue: true
                 })

        assert red < 40 and green > 120 and blue < 40
      end,
      3_000
    )
  end

  test "a screenshot Chrome is slow over holds nobody up", %{task: task, page: page} do
    set_mimic_global()
    test = self()

    Mimic.stub(Browser, :send_request, fn _connection, "Page.captureScreenshot", _params ->
      send(test, :photographing)
      make_ref()
    end)

    Phoenix.PubSub.subscribe(Rail.PubSub, "browser:#{task.id}:qa")
    {:ok, session} = Tools.start_browser_session(task, "qa")
    {:ok, _navigated} = BrowserSession.call(session, "Page.navigate", %{url: page})
    assert_receive :photographing, 10_000

    send(session, :tick)

    assert "" <> _frame = BrowserSession.last_frame(session)
    assert {:ok, _evaluated} = BrowserSession.call(session, "Runtime.evaluate", %{expression: "1"})
  end

  test "a tab nobody is watching sends nothing until somebody is", %{task: task, page: page} do
    {:ok, session} = Tools.start_browser_session(task, "qa")
    {:ok, _navigated} = BrowserSession.call(session, "Page.navigate", %{url: page})

    eventually(fn -> assert %BrowserSession{holding?: true} = :sys.get_state(session) end, 10_000)
    assert BrowserSession.last_frame(session) == nil

    Phoenix.PubSub.subscribe(Rail.PubSub, "browser:#{task.id}:qa")
    assert_receive {:browser_frame, _task_id, _name, _data}, 10_000

    eventually(fn -> assert "" <> _frame = BrowserSession.last_frame(session) end)
  end

  test "a tab that goes before it can be photographed keeps its last frame", %{task: task, page: page} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "browser:#{task.id}:qa")
    {:ok, session} = Tools.start_browser_session(task, "qa")
    %Session{browser_context_id: context} = Repo.get_by!(Session, task_id: task.id)
    {:ok, _navigated} = BrowserSession.call(session, "Page.navigate", %{url: page})
    assert_receive {:browser_frame, _task_id, _name, _data}, 10_000

    {:ok, %{url: url}} = ensure_browser_host(task: task, start: false)
    {:ok, connection} = Browser.start_link(url: url)
    {:ok, _closed} = Browser.call(connection, "Target.disposeBrowserContext", %{browserContextId: context})
    GenServer.stop(connection)

    Process.sleep(500)
    assert Process.alive?(session)
    assert Tools.get_browser_frame(task, "qa")
  end

  test "keeps what the browser complains about and drops the rest", %{task: task} do
    {:ok, session} = Tools.start_browser_session(task, "qa")

    events = [
      {"Runtime.exceptionThrown", %{"exceptionDetails" => %{"text" => "x is not a function", "url" => "/bills/new"}}},
      {"Runtime.exceptionThrown", %{"exceptionDetails" => %{}}},
      {"Runtime.consoleAPICalled",
       %{
         "type" => "error",
         "args" => [%{"value" => "total is"}, %{"description" => "Error: nope"}, %{"type" => "object"}]
       }},
      {"Runtime.consoleAPICalled", %{"type" => "log", "args" => [%{"value" => "just chatter"}]}},
      {"Log.entryAdded", %{"entry" => %{"level" => "error", "text" => "mixed content", "url" => "/bills"}}},
      {"Log.entryAdded", %{"entry" => %{"level" => "info", "text" => "hello"}}},
      {"Network.responseReceived", %{"response" => %{"status" => 500, "statusText" => "Server Error", "url" => "/api"}}},
      {"Network.responseReceived", %{"response" => %{"status" => 200, "statusText" => "OK", "url" => "/api"}}},
      {"Network.loadingFailed", %{"errorText" => "net::ERR_FAILED", "type" => "Image"}},
      {"Inspector.targetCrashed", %{}},
      {"Page.frameNavigated", %{}}
    ]

    for {method, params} <- events, do: send(session, {:cdp_event, method, params})

    send(session, :tick)

    assert [exception, unnamed, console, log, response, failed, crash] = BrowserSession.drain_problems(session)

    assert %{kind: :exception, detail: "x is not a function", url: "/bills/new"} = exception
    assert %{kind: :exception, detail: "Uncaught exception"} = unnamed
    assert %{kind: :console, detail: ~s(total is Error: nope "object")} = console
    assert %{kind: :log, detail: "mixed content", url: "/bills"} = log
    assert %{kind: :response, detail: "500 Server Error", url: "/api"} = response
    assert %{kind: :response, detail: "net::ERR_FAILED", url: "Image"} = failed
    assert %{kind: :crash, detail: "The page crashed."} = crash

    assert BrowserSession.drain_problems(session) == []
  end

  test "the session goes when its connection does", %{task: task} do
    {:ok, session} = Tools.start_browser_session(task, "qa")

    {:links, links} = Process.info(session, :links)

    connection =
      links
      |> Enum.filter(&is_pid/1)
      |> Enum.find(fn pid ->
        {:dictionary, dictionary} = Process.info(pid, :dictionary)

        dictionary[:"$initial_call"] == {Browser, :init, 1}
      end)

    reference = Process.monitor(session)
    GenServer.stop(connection, :shutdown)

    assert_receive {:DOWN, ^reference, :process, ^session, {:browser_gone, :shutdown}}, 10_000
  end

  test "a browser that is not there leaves nothing live behind", %{sandbox: sandbox, task: task} do
    Repo.update!(Sandbox.changeset(sandbox, %{status: :stopped}))

    assert {:error, {:browser_unavailable, :down}} = Tools.start_browser_session(task, "qa")

    assert %Session{status: :finished, finished_at: %DateTime{}} = Repo.get_by!(Session, task_id: task.id)
    assert Tools.get_browser_session(task, "qa") == nil
  end
end
