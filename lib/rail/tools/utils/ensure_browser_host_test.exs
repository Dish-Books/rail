defmodule Rail.Tools.Utils.EnsureBrowserHostTest do
  use Rail.DataCase, async: false

  import Rail.Tools.Utils.EnsureBrowserHost

  alias Rail.Tools
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.DevtoolsBridge
  alias Rail.Tools.Schemas.Sandbox

  # Each test gets a browser root of its own, so the Chrome the rest of the suite
  # shares is neither found nor disturbed here.
  setup do
    set_mimic_global()
    root = Path.join(System.tmp_dir!(), "rail-host-#{System.unique_integer([:positive])}")
    stub(Rail, :browser_root, fn -> root end)
    on_exit(fn -> File.rm_rf(root) end)

    %{root: root, profile: Path.join(root, "profile")}
  end

  # Chrome announces itself by writing its port and websocket path into the
  # profile, and a port that answers is a Chrome that is up.
  test "a Chrome that is already answering is used as it is", %{profile: profile} do
    {:ok, listening} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listening)
    File.mkdir_p!(profile)
    File.write!(Path.join(profile, "DevToolsActivePort"), "#{port}\n/devtools/browser/abc\n")
    reject(Tools, :spawn_os_process, 3)

    url = "ws://127.0.0.1:#{port}/devtools/browser/abc"

    assert {:ok, %{url: ^url, port: ^port}} = ensure_browser_host()
  end

  # An address left behind by a Chrome that has since died is not a Chrome.
  test "an address nobody answers on is a Chrome that is down", %{profile: profile} do
    {:ok, listening} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listening)
    :gen_tcp.close(listening)
    File.mkdir_p!(profile)
    File.write!(Path.join(profile, "DevToolsActivePort"), "#{port}\n/devtools/browser/abc\n")

    assert {:error, :down} = ensure_browser_host(start: false)
  end

  test "asking without starting says so when nothing is up" do
    reject(Tools, :spawn_os_process, 3)

    assert {:error, :down} = ensure_browser_host(start: false)
  end

  # Beside Rail it is a detached process, with a lock from a Chrome that did not
  # exit cleanly cleared first so the profile is not refused.
  test "starts Chrome beside Rail when nothing is up", %{profile: profile} do
    {:ok, listening} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listening)
    File.mkdir_p!(profile)
    File.write!(Path.join(profile, "SingletonLock"), "")

    expect(Tools, :spawn_os_process, fn _executable, args, _opts ->
      refute File.exists?(Path.join(profile, "SingletonLock"))
      assert "--user-data-dir=#{profile}" in args
      assert "--headless=new" in args
      File.write!(Path.join(profile, "DevToolsActivePort"), "#{port}\n/devtools/browser/fresh\n")
      {:ok, nil, 4242}
    end)

    assert {:ok, %{url: "ws://127.0.0.1:" <> _rest, port: ^port}} = ensure_browser_host()
  end

  # Chrome's log is the only account of why it never answered.
  test "a Chrome that never answers says what it logged" do
    stub(Tools, :terminate_os_process, fn _os_pid, _opts -> :ok end)

    stub(Tools, :spawn_os_process, fn _executable, _args, opts ->
      File.write!(opts[:stdout_path], "starting\nNo usable sandbox!\n")
      {:ok, nil, System.unique_integer([:positive])}
    end)

    assert {:error, {:devtools_never_answered, "starting\nNo usable sandbox!"}} =
             ensure_browser_host(ready_timeout_ms: 200)
  end

  test "a Chrome that never answers or logs says the log is missing" do
    stub(Tools, :terminate_os_process, fn _os_pid, _opts -> :ok end)
    stub(Tools, :spawn_os_process, fn _executable, _args, _opts -> {:ok, nil, System.unique_integer([:positive])} end)

    assert {:error, {:devtools_never_answered, "chrome.log unreadable: enoent"}} =
             ensure_browser_host(ready_timeout_ms: 200)
  end

  # Chrome now and then hangs before it listens, so a hung one is killed with its
  # children and started once more before this gives up.
  test "a Chrome that hangs on its way up is killed and started again" do
    test_pid = self()

    stub(Tools, :spawn_os_process, fn _executable, _args, _opts ->
      os_pid = System.unique_integer([:positive])
      send(test_pid, {:spawned, os_pid})
      {:ok, nil, os_pid}
    end)

    stub(Tools, :terminate_os_process, fn os_pid, opts ->
      send(test_pid, {:terminated, os_pid, opts})
      :ok
    end)

    assert {:error, {:devtools_never_answered, _log}} = ensure_browser_host(ready_timeout_ms: 200)

    assert_received {:spawned, first}
    assert_received {:terminated, ^first, [group: true]}
    assert_received {:spawned, second}
    assert_received {:terminated, ^second, [group: true]}
    refute_received {:spawned, _third}
  end

  test "a machine with no Chrome says so" do
    stub(File, :exists?, fn _path -> false end)

    assert {:error, :chrome_not_found} = ensure_browser_host()
  end

  describe "under Docker" do
    setup %{project: project} do
      stub(Rail, :sandbox_runtime, fn -> :docker end)

      {:ok, issue} = Rail.Issues.create_issue(system_scope(), project, %{title: "Browser", description: "x"})
      {:ok, task} = Rail.Pipeline.create_task(issue, :plan)

      sandbox =
        Repo.insert!(%Sandbox{
          task_id: task.id,
          engine: :docker,
          image: "rail-sandbox:latest",
          volume: "rail-v-browser",
          status: :running,
          container_id: "c-sbx"
        })

      on_exit(fn -> DevtoolsBridge.stop(sandbox.id) end)

      Req.Test.stub(DevtoolsBridge, fn conn ->
        assert conn.request_path == "/json/version"
        Req.Test.json(conn, %{"webSocketDebuggerUrl" => "ws://127.0.0.1:9222/devtools/browser/b-1"})
      end)

      %{sandbox: sandbox, task: task}
    end

    test "a task's sandbox gets a Chrome of its own beside it, which Rail reaches through the sandbox's socket", %{
      sandbox: %{id: sandbox_id} = sandbox,
      task: %{scratch_path: scratch_path} = task
    } do
      test_pid = self()
      name = "/containers/rail-#{sandbox.id}-browser/json"

      Req.Test.stub(Docker, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", ^name} ->
            conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "No such container"})

          {"POST", "/containers/create"} ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            send(test_pid, {:created, conn.query_string, Jason.decode!(body)})
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"Id" => "b-1"})

          {"POST", "/containers/b-1/start"} ->
            Plug.Conn.send_resp(conn, 204, "")
        end
      end)

      # The bridge already up is the one used.
      assert {:ok, bridge} = DevtoolsBridge.ensure(sandbox.id, 9222)
      url = "ws://127.0.0.1:#{bridge}/devtools/browser/b-1"
      assert {:ok, %{url: ^url, port: 9222}} = ensure_browser_host(task: task)

      created = "name=rail-#{sandbox.id}-browser"

      assert_received {:created, ^created,
                       %{
                         "Cmd" => ["chromium", "--headless=new", "--remote-debugging-port=9222" | _flags],
                         "User" => "1000:1000",
                         "Labels" => %{"dev.railai.sidecar" => ^sandbox_id},
                         "HostConfig" => %{
                           "NetworkMode" => "container:c-sbx",
                           "Mounts" => [
                             %{"Source" => "rail-v-browser-scratch", "Target" => ^scratch_path, "ReadOnly" => true}
                           ]
                         }
                       }}
    end

    test "a Chrome that stopped is started again, and a running one is used as it is", %{sandbox: sandbox, task: task} do
      test_pid = self()
      name = "/containers/rail-#{sandbox.id}-browser/json"
      {:ok, running} = Agent.start_link(fn -> false end)

      Req.Test.stub(Docker, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", ^name} ->
            Req.Test.json(conn, %{"Id" => "b-1", "State" => %{"Running" => Agent.get(running, & &1)}})

          {"POST", "/containers/b-1/start"} ->
            send(test_pid, :started)
            Agent.update(running, fn _stopped -> true end)
            Plug.Conn.send_resp(conn, 204, "")
        end
      end)

      assert {:ok, %{port: 9222}} = ensure_browser_host(task: task)
      assert_received :started
      assert {:ok, %{port: 9222}} = ensure_browser_host(task: task)
      refute_received :started
    end

    test "asked only, nothing is started: no Chrome, a stopped one or no running sandbox is down", %{
      sandbox: sandbox,
      task: task
    } do
      name = "/containers/rail-#{sandbox.id}-browser/json"

      for answer <- [
            &(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{})),
            &Req.Test.json(&1, %{"Id" => "b-1", "State" => %{"Running" => false}})
          ] do
        Req.Test.stub(Docker, fn %{method: "GET", request_path: ^name} = conn -> answer.(conn) end)
        assert {:error, :down} = ensure_browser_host(task: task, start: false)
      end

      Repo.update!(Sandbox.changeset(sandbox, %{status: :stopped}))
      assert {:error, :down} = ensure_browser_host(task: task)
    end

    test "a Chrome that never answers, or a Docker that cannot be reached, says so", %{sandbox: sandbox, task: task} do
      name = "/containers/rail-#{sandbox.id}-browser/json"
      Req.Test.stub(Docker, fn conn -> Req.Test.json(conn, %{"Id" => "b-1", "State" => %{"Running" => true}}) end)
      Req.Test.stub(DevtoolsBridge, &Plug.Conn.send_resp(&1, 500, ""))

      assert {:error, :devtools_never_answered} = ensure_browser_host(task: task, ready_timeout_ms: 200)
      assert {:error, :devtools_never_answered} = ensure_browser_host(task: task, start: false)

      Req.Test.stub(Docker, fn %{request_path: ^name} = conn -> Req.Test.transport_error(conn, :econnrefused) end)
      assert {:error, %Req.TransportError{reason: :econnrefused}} = ensure_browser_host(task: task)
    end
  end

  describe "on a k8s host" do
    setup %{project: project} do
      stub(Rail, :sandbox_runtime, fn -> :docker end)
      kube = RailTest.FakeKube.start()
      host = k8s_host()

      {:ok, issue} = Rail.Issues.create_issue(system_scope(), project, %{title: "Browser", description: "x"})
      {:ok, task} = Rail.Pipeline.create_task(issue, :plan)

      sandbox =
        Repo.insert!(%Sandbox{
          task_id: task.id,
          host_id: host.id,
          engine: :k8s,
          image: "registry.test/dishbooks/sandbox:1",
          volume: "rail-sbx-browser",
          status: :running,
          container_id: "rail-sbx-browser-x1"
        })

      RailTest.FakeKube.put_pod(kube, "rail-sbx-browser-x1", %{"railai.dev/sandbox" => sandbox.id})
      on_exit(fn -> DevtoolsBridge.stop(sandbox.id) end)

      Req.Test.stub(DevtoolsBridge, fn conn ->
        Req.Test.json(conn, %{"webSocketDebuggerUrl" => "ws://127.0.0.1:9222/devtools/browser/b-1"})
      end)

      %{kube: kube, sandbox: sandbox, task: task}
    end

    test "a task's pod gets a Chrome of its own as an ephemeral container, from Rail's image, reading its scratch", %{
      kube: kube,
      task: %{scratch_path: scratch_path} = task
    } do
      assert {:ok, %{port: 9222}} = ensure_browser_host(task: task)

      assert_received {:kube, "PATCH", "/api/v1/namespaces/rail-sandboxes/pods/rail-sbx-browser-x1/ephemeralcontainers",
                       %{
                         "spec" => %{
                           "ephemeralContainers" => [
                             %{
                               "name" => "browser",
                               "image" => "registry.test/rail/rail-sandbox:1",
                               "command" => ["chromium", "--headless=new", "--remote-debugging-port=9222" | _flags],
                               "securityContext" => %{"allowPrivilegeEscalation" => false},
                               "volumeMounts" => [
                                 %{"name" => "scratch", "mountPath" => ^scratch_path, "readOnly" => true},
                                 %{"name" => "shm", "mountPath" => "/dev/shm"}
                               ]
                             }
                           ]
                         }
                       }}

      # Running, it is used as it is; once it has exited, another joins the pod in its place.
      assert {:ok, %{port: 9222}} = ensure_browser_host(task: task)
      refute_received {:kube, "PATCH", _path, _body}

      RailTest.FakeKube.update(kube, fn state ->
        update_in(
          state,
          [:pods, "rail-sbx-browser-x1", "status", "ephemeralContainerStatuses", Access.at(0)],
          fn status ->
            %{status | "state" => %{"terminated" => %{"exitCode" => 137}}}
          end
        )
      end)

      assert {:error, :down} = ensure_browser_host(task: task, start: false)
      assert {:ok, %{port: 9222}} = ensure_browser_host(task: task)

      assert_received {:kube, "PATCH", _path, %{"spec" => %{"ephemeralContainers" => [%{"name" => "browser-2"}]}}}
    end

    test "asked only, a pod with no browser is down, and one being pulled is on its way", %{kube: kube, task: task} do
      assert {:error, :down} = ensure_browser_host(task: task, start: false)
      refute_received {:kube, "PATCH", _path, _body}

      RailTest.FakeKube.update(kube, fn state ->
        state
        |> put_in([:pods, "rail-sbx-browser-x1", "spec", "ephemeralContainers"], [%{"name" => "browser"}])
        |> put_in([:pods, "rail-sbx-browser-x1", "status", "ephemeralContainerStatuses"], [
          %{"name" => "browser", "state" => %{"waiting" => %{"reason" => "ContainerCreating"}}}
        ])
      end)

      assert {:ok, %{port: 9222}} = ensure_browser_host(task: task, start: false)

      RailTest.FakeKube.update(kube, &%{&1 | pods: %{}})
      assert {:error, {:kube_api_error, 404, _body}} = ensure_browser_host(task: task)
    end
  end
end
