defmodule Rail.Tools.HostSocketTest do
  # The socket's callbacks are called in this process, which stands for the connection.
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Tools
  alias Rail.Tools.HostRegistry
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxHost
  alias Rail.Tools.Workers.ReconcileOsProcesses

  setup do
    key = "HS#{System.unique_integer([:positive])}"

    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Hosts",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        clone_path: "/tmp/#{key}/clone"
      })

    tasks =
      for n <- 1..3 do
        issue =
          %Issue{}
          |> Issue.changeset(%{project_id: project.id, identifier: "#{key}-#{n}", title: "Host #{n}", state: :todo})
          |> Repo.insert!()

        %Task{}
        |> Task.changeset(
          %{
            issue_id: issue.id,
            stage: :engineer,
            worktree_name: "host-#{n}",
            worktree_path: "/tmp/#{key}/host-#{n}",
            scratch_path: "/tmp/#{key}/scratch-#{n}"
          },
          project.id
        )
        |> Repo.insert!()
      end

    {%SandboxHost{id: host_id} = host, token} = mac_host(%{"name" => "dishbooks-mac-mini"})
    Phoenix.PubSub.subscribe(Rail.PubSub, "sandbox_hosts")
    Phoenix.PubSub.subscribe(Rail.PubSub, "sandboxes")

    {:ok, state} =
      HostSocket.connect([{"x-rail-host-token", token}, {"x-rail-host", "0.1.0"}], {:access, nil}, "203.0.113.7")

    %{host: host, host_id: host_id, token: token, tasks: tasks, state: state}
  end

  describe "connect/3" do
    test "names the host its token opens, with the version and address it came with", %{host: host, state: state} do
      assert %HostSocket{version: "0.1.0", address: "203.0.113.7"} = state
      assert state.host_id == host.id
    end

    test "refuses a missing or unknown token" do
      assert :error = HostSocket.connect([], {:access, nil}, nil)
      assert :error = HostSocket.connect([{"x-rail-host-token", "nope"}], {:access, nil}, nil)
    end

    test "lets a host in only the way its row says it connects", %{host: host, token: token} do
      assert :error = HostSocket.connect([{"x-rail-host-token", token}], :private, "10.0.0.7")

      {:ok, host} = Tools.update_sandbox_host(system_scope(), host, %{"connection" => "private"})
      assert {:ok, %HostSocket{}} = HostSocket.connect([{"x-rail-host-token", token}], :private, "10.0.0.7")
      assert :error = HostSocket.connect([{"x-rail-host-token", token}], {:access, nil}, nil)

      {:ok, _host} =
        Tools.update_sandbox_host(system_scope(), host, %{
          "connection" => "access",
          "access_client_id" => "dishbooks-mac-mini.access"
        })

      assert {:ok, %HostSocket{}} =
               HostSocket.connect([{"x-rail-host-token", token}], {:access, "dishbooks-mac-mini.access"}, nil)

      assert :error = HostSocket.connect([{"x-rail-host-token", token}], {:access, "other.access"}, nil)
    end
  end

  test "a host that reconnects takes the name over from its last connection", %{host: host, state: state} do
    old = connect_host(host.id, self())
    Process.unlink(old)
    ref = Process.monitor(old)

    assert {:ok, ^state} = HostSocket.init(state)
    assert_receive {:DOWN, ^ref, :process, ^old, :killed}
    me = self()
    assert [{^me, nil}] = Registry.lookup(HostRegistry, host.id)
  end

  describe "hello" do
    test "records what the host has and is welcomed, and admission is asked to look again", %{
      host: host,
      host_id: host_id,
      state: state
    } do
      {:ok, state} = HostSocket.init(state)

      hello = %{
        "t" => "hello",
        "version" => "0.2.0",
        "os" => "darwin",
        "arch" => "arm64",
        "cpus" => 6,
        "memory_gb" => 12,
        "slots" => 1,
        "sandboxes" => []
      }

      assert {:push, [welcome], ^state} = HostSocket.handle_in({Jason.encode!(hello), opcode: :text}, state)
      assert [%{"t" => "welcome", "host" => ^host_id, "ping_ms" => 20_000}] = runner_frames([welcome])

      assert %SandboxHost{
               reported: %{"cpus" => 6, "memory_gb" => 12, "slots" => 1, "version" => "0.2.0", "os" => "darwin"},
               connected_at: %DateTime{},
               address: "203.0.113.7"
             } = Repo.reload!(host)

      assert_received {:sandbox_host_changed, ^host_id}
      assert_enqueued(worker: ReconcileOsProcesses)
    end

    test "a hello with no version keeps the one the request named", %{host: host, state: state} do
      {:push, _frames, _state} =
        HostSocket.handle_in({Jason.encode!(%{"t" => "hello", "sandboxes" => []}), opcode: :text}, state)

      assert %SandboxHost{reported: %{"version" => "0.1.0"}} = Repo.reload!(host)
    end

    test "brings what the host holds in line with what Rail has", %{host: host, state: state, tasks: [one, two, three]} do
      up = Repo.insert!(%Sandbox{task_id: one.id, host_id: host.id, engine: :mac, status: :running})

      %Sandbox{id: stopped_id} =
        stopped = Repo.insert!(%Sandbox{task_id: two.id, host_id: host.id, engine: :mac, status: :stopped})

      still = Repo.insert!(%Sandbox{task_id: three.id, host_id: host.id, engine: :mac, status: :running})

      hello = %{
        "t" => "hello",
        "sandboxes" => [
          %{"id" => stopped.id, "state" => "running"},
          %{"id" => still.id, "state" => "running"},
          %{"id" => "sbx_unknown", "state" => "stopped"}
        ]
      }

      assert {:push, [_welcome | calls], state} = HostSocket.handle_in({Jason.encode!(hello), opcode: :text}, state)

      assert [
               %{"t" => "call", "id" => "c1", "method" => "stop", "params" => %{"sandbox" => ^stopped_id}},
               %{"t" => "call", "id" => "c2", "method" => "delete", "params" => %{"sandbox" => "sbx_unknown"}}
             ] = calls |> runner_frames() |> Enum.sort_by(& &1["id"])

      # The one Rail thought was up that the host no longer runs is stopped; the rest are as they were.
      assert %Sandbox{status: :stopped, token_hash: nil} = Repo.reload!(up)
      assert %Sandbox{status: :running} = Repo.reload!(still)

      # Nobody waits on those calls' replies.
      assert {:ok, %HostSocket{calls: calls}} =
               HostSocket.handle_in({Jason.encode!(%{"t" => "reply", "id" => "c1", "ok" => true}), opcode: :text}, state)

      refute Map.has_key?(calls, "c1")
    end
  end

  test "a change in capacity is recorded", %{host: host, state: state} do
    {:push, _frames, state} =
      HostSocket.handle_in(
        {Jason.encode!(%{"t" => "hello", "cpus" => 6, "slots" => 1, "sandboxes" => []}), opcode: :text},
        state
      )

    assert {:ok, ^state} =
             HostSocket.handle_in({Jason.encode!(%{"t" => "capacity", "cpus" => 8, "os" => "x"}), opcode: :text}, state)

    assert %SandboxHost{reported: %{"cpus" => 8, "slots" => 1} = reported} = Repo.reload!(host)
    refute Map.has_key?(reported, "os")
  end

  describe "state" do
    test "a sandbox whose runner went is stopped, and one whose user went is ended", %{
      host: host,
      state: state,
      tasks: [one, two | _rest]
    } do
      stopping = Repo.insert!(%Sandbox{task_id: one.id, host_id: host.id, engine: :mac, status: :running})
      going = Repo.insert!(%Sandbox{task_id: two.id, host_id: host.id, engine: :mac, status: :stopped})

      for {id, held} <- [{stopping.id, "stopped"}, {going.id, "gone"}] do
        message = %{"t" => "state", "sandbox" => id, "state" => held, "reason" => "exited"}
        assert {:ok, ^state} = HostSocket.handle_in({Jason.encode!(message), opcode: :text}, state)
      end

      assert %Sandbox{status: :stopped} = Repo.reload!(stopping)
      assert %Sandbox{status: :ended, ended_at: %DateTime{}} = Repo.reload!(going)
      assert_received :sandboxes_changed
    end

    test "says nothing of a sandbox that is not this host's", %{state: state, tasks: [one | _rest]} do
      {other, _token} = mac_host()
      theirs = Repo.insert!(%Sandbox{task_id: one.id, host_id: other.id, engine: :mac, status: :running})
      message = %{"t" => "state", "sandbox" => theirs.id, "state" => "stopped"}

      assert {:ok, ^state} = HostSocket.handle_in({Jason.encode!(message), opcode: :text}, state)
      assert %Sandbox{status: :running} = Repo.reload!(theirs)
    end
  end

  describe "call/4" do
    test "sends a call and hands its caller the host's reply", %{host: host, state: state} do
      {:ok, state} = HostSocket.init(state)
      test_pid = self()
      caller = spawn(fn -> send(test_pid, {:called, HostSocket.call(host.id, "create", %{sandbox: "sbx_1"})}) end)

      assert_receive {:call, ^caller, _ref, "create", %{sandbox: "sbx_1"}} = call
      assert {:push, [frame], state} = HostSocket.handle_info(call, state)
      assert [%{"t" => "call", "id" => "c1", "method" => "create"}] = runner_frames([frame])

      reply = %{"t" => "reply", "id" => "c1", "ok" => true, "result" => %{"home" => "/Users/rail-1"}}
      assert {:ok, _state} = HostSocket.handle_in({Jason.encode!(reply), opcode: :text}, state)
      assert_receive {:called, {:ok, %{"home" => "/Users/rail-1"}}}
    end

    test "an error the host gives back is the caller's", %{host: host, state: state} do
      {:ok, state} = HostSocket.init(state)
      test_pid = self()
      spawn(fn -> send(test_pid, {:called, HostSocket.call(host.id, "delete", %{})}) end)

      assert_receive {:call, _from, _ref, "delete", _params} = call
      {:push, _frame, state} = HostSocket.handle_info(call, state)
      reply = %{"t" => "reply", "id" => "c1", "ok" => false, "error" => "no such user"}
      {:ok, _state} = HostSocket.handle_in({Jason.encode!(reply), opcode: :text}, state)
      assert_receive {:called, {:error, "no such user"}}
    end

    test "a host that is not connected, gives no answer in time, or drops is offline", %{host: host} do
      assert {:error, :host_offline} = HostSocket.call(host.id, "stop", %{})

      test_pid = self()

      silent =
        spawn(fn ->
          {:ok, _owner} = Registry.register(HostRegistry, host.id, nil)
          send(test_pid, :registered)
          Process.sleep(:infinity)
        end)

      assert_receive :registered
      assert {:error, :timeout} = HostSocket.call(host.id, "stop", %{}, 20)
      ref = Process.monitor(silent)
      Process.exit(silent, :kill)
      assert_receive {:DOWN, ^ref, :process, ^silent, :killed}

      dying =
        spawn(fn ->
          {:ok, _owner} = Registry.register(HostRegistry, host.id, nil)
          send(test_pid, :registered)

          receive do
            {:call, _from, _ref, _method, _params} -> exit(:gone)
          end
        end)

      assert_receive :registered
      assert {:error, :host_offline} = HostSocket.call(host.id, "stop", %{})
      refute Process.alive?(dying)
    end
  end

  test "disconnect/1 closes a connection, and does nothing for a host with none", %{host: host, state: state} do
    assert :ok = HostSocket.disconnect(host.id)
    {:ok, state} = HostSocket.init(state)
    assert :ok = HostSocket.disconnect(host.id)
    assert_received :disconnect
    assert {:stop, :normal, ^state} = HostSocket.handle_info(:disconnect, state)
  end

  test "a binary frame closes the socket, and anything else unasked for is let be", %{state: state} do
    assert {:stop, :normal, ^state} = HostSocket.handle_in({<<0, 0, 0, 1, 0>>, opcode: :binary}, state)
    assert {:ok, ^state} = HostSocket.handle_in({Jason.encode!(%{"t" => "later"}), opcode: :text}, state)
    assert {:ok, ^state} = HostSocket.handle_control({"", opcode: :ping}, state)
    assert {:ok, ^state} = HostSocket.handle_info(:whatever, state)
  end

  test "when the connection ends, waiting callers hear it is offline and the host is marked seen", %{
    host: host,
    host_id: host_id,
    state: state
  } do
    ref = make_ref()
    state = %{state | calls: %{"c1" => {self(), ref}, "c2" => nil}}

    assert :ok = HostSocket.terminate(:normal, state)
    assert_received {^ref, {:error, :host_offline}}
    assert_received {:sandbox_host_changed, ^host_id}
    assert %SandboxHost{seen_at: %DateTime{}} = Repo.reload!(host)

    Repo.delete!(Repo.reload!(host))
    assert :ok = HostSocket.terminate(:normal, %{state | calls: %{}})
  end

  describe "caches" do
    setup %{tasks: [task | _rest]} do
      project = Repo.preload(task, :project).project
      head = String.duplicate("ab", 20)

      stub(Tools, :run, fn
        "git", ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/main"], _opts -> {head <> "\n", 0}
        # The branch has no .rail/sandbox.yml.
        "git", ["ls-tree" | _tree], _opts -> {"", 0}
      end)

      {:ok, %{id: project_id}} =
        Projects.update_project(system_scope(), project, %{
          platform_settings: [%{platform: :ios, toolchain_command: "bin/setup"}]
        })

      %{project_id: project_id, head: head}
    end

    test "a host that says hello is told to build each project's cache", %{
      state: state,
      project_id: project_id,
      head: head
    } do
      {:ok, state} = HostSocket.init(state)
      hello = Jason.encode!(%{"t" => "hello", "sandboxes" => []})
      assert {:push, [_welcome | calls], _state} = HostSocket.handle_in({hello, opcode: :text}, state)

      assert %{"method" => "cache", "params" => %{"project" => ^project_id, "commit" => ^head, "command" => "bin/setup"}} =
               calls |> runner_frames() |> Enum.find(&(&1["method"] == "cache"))
    end

    test "tell/3 sends a call nobody waits on to a connected host, and nothing to one that isn't", %{
      host: host,
      state: state
    } do
      assert :ok = HostSocket.tell(host.id, "cache", %{project: "prj_1"})
      refute_received {:tell, _method, _params}

      {:ok, state} = HostSocket.init(state)
      assert :ok = HostSocket.tell(host.id, "cache", %{project: "prj_1"})
      assert_received {:tell, "cache", %{project: "prj_1"}} = told
      assert {:push, [frame], state} = HostSocket.handle_info(told, state)
      assert [%{"t" => "call", "id" => "c1", "method" => "cache"}] = runner_frames([frame])
      assert %{"c1" => nil} = state.calls
    end

    test "a cache the host could not build is logged", %{state: state} do
      ok = Jason.encode!(%{"t" => "cached", "project" => "prj_1", "commit" => "abc", "ok" => true})
      assert {:ok, ^state} = HostSocket.handle_in({ok, opcode: :text}, state)

      failed =
        Jason.encode!(%{"t" => "cached", "project" => "prj_1", "commit" => "abc", "ok" => false, "error" => "it broke"})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, ^state} = HostSocket.handle_in({failed, opcode: :text}, state)
        end)

      assert log =~ "could not build project prj_1's cache at abc: it broke"
    end
  end

  test "authorize/2 names the host a request's token opens", %{host_id: host_id, token: token} do
    assert {:ok, %SandboxHost{id: ^host_id}} = HostSocket.authorize([{"x-rail-host-token", token}], {:access, nil})
    assert :error = HostSocket.authorize([{"x-rail-host-token", token}], :private)
  end
end
