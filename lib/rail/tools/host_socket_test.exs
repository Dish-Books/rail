defmodule Rail.Tools.HostSocketTest do
  # The socket's callbacks are called in this process, which stands for the connection.
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.HostRegistry
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.OsProcess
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
            branch_name: "host-#{n}",
            checkout_path: "/tmp/#{key}/host-#{n}",
            scratch_path: "/tmp/#{key}/scratch-#{n}"
          },
          project.id
        )
        |> Repo.insert!()
      end

    {%SandboxHost{id: host_id} = host, token} = mac_host(%{"name" => "dishbooks-mac-mini"})
    Phoenix.PubSub.subscribe(Rail.PubSub, "sandbox_hosts")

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

    test "keeps the Mac's SSH host key, which the tasks it lends to pin", %{host: host, state: state} do
      hello = %{"t" => "hello", "ssh_host_key" => "ssh-ed25519 AAAAhostkey", "sandboxes" => []}
      {:push, _frames, _state} = HostSocket.handle_in({Jason.encode!(hello), opcode: :text}, state)
      assert %SandboxHost{reported: %{"ssh_host_key" => "ssh-ed25519 AAAAhostkey"}} = Repo.reload!(host)
    end

    test "brings the users the Mac holds in line with the grants Rail has", %{
      host: host,
      state: state,
      tasks: [lent, %Task{id: running_id} = running, %Task{id: idle_id} = idle]
    } do
      {:ok, role} =
        Roles.create_role(system_scope(), Repo.preload(lent, :project).project, %{
          stage: :engineer,
          cli: :claude,
          name: "Engineer",
          model: "claude-mac",
          system_prompt: "Build it."
        })

      {:ok, run} =
        Pipeline.create_run(%{task_id: lent.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

      os_process =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: lent.id,
          kind: :check,
          platform: :ios,
          stream_path: "/dev/null",
          status: :running,
          started_at: DateTime.utc_now()
        })

      connect_host(host.id, self(), %{"create" => {:ok, %{"user" => "rail-lent"}}})
      {:ok, _grant, _files} = Tools.grant_mac(os_process)
      Repo.update!(Ecto.Changeset.change(idle, cleaned_up_at: DateTime.utc_now()))

      hello = %{
        "t" => "hello",
        "sandboxes" => [
          %{"id" => lent.id, "state" => "running"},
          %{"id" => running.id, "state" => "running"},
          %{"id" => idle.id, "state" => "stopped"},
          %{"id" => "tsk_unknown", "state" => "stopped"}
        ]
      }

      assert {:push, [_welcome | calls], state} = HostSocket.handle_in({Jason.encode!(hello), opcode: :text}, state)

      # The lent task's user is let be; one running without a grant is stopped; a cleaned-up or unknown task's goes.
      assert [
               %{"method" => "delete", "params" => %{"sandbox" => ^idle_id}},
               %{"method" => "delete", "params" => %{"sandbox" => "tsk_unknown"}},
               %{"method" => "stop", "params" => %{"sandbox" => ^running_id, "grace_ms" => 10_000}}
             ] = calls |> runner_frames() |> Enum.sort_by(&{&1["method"], &1["params"]["sandbox"] == "tsk_unknown"})

      # Nobody waits on those calls' replies.
      assert {:ok, %HostSocket{calls: calls}} =
               HostSocket.handle_in({Jason.encode!(%{"t" => "reply", "id" => "c1", "ok" => true}), opcode: :text}, state)

      refute Map.has_key?(calls, "c1")
    end

    test "a stopped user whose task holds no grant is let be", %{state: state, tasks: [task | _rest]} do
      hello = %{"t" => "hello", "sandboxes" => [%{"id" => task.id, "state" => "stopped"}]}
      assert {:push, [_welcome], _state} = HostSocket.handle_in({Jason.encode!(hello), opcode: :text}, state)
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

  test "what the Mac says of a task's user is only noted", %{state: state, tasks: [task | _rest]} do
    message = %{"t" => "state", "sandbox" => task.id, "state" => "stopped", "reason" => "exited"}
    assert {:ok, ^state} = HostSocket.handle_in({Jason.encode!(message), opcode: :text}, state)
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

  test "a binary frame for no channel, and anything else unasked for, is let be", %{state: state} do
    assert {:ok, ^state} = HostSocket.handle_in({<<0, 0, 0, 1, 0>>, opcode: :binary}, state)
    assert {:ok, ^state} = HostSocket.handle_in({<<0, 0, 0, 9, 0, 0::64, "x">>, opcode: :binary}, state)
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

  describe "a tcp channel" do
    test "is opened for its owner, to the sshd of the Mac, for the task's user", %{host: host, state: state} do
      {:ok, state} = HostSocket.init(state)
      test_pid = self()
      owner = spawn(fn -> send(test_pid, {:opened, HostSocket.open_tcp(host.id, "tsk_1", 2)}) end)

      assert_receive {:open_tcp, ^owner, _ref, "tsk_1", 2} = open
      assert {:push, [frame], _state} = HostSocket.handle_info(open, state)
      assert [%{"t" => "open", "ch" => 1, "kind" => "tcp", "sandbox" => "tsk_1"}] = runner_frames([frame])
      conn = self()
      assert_receive {:opened, {:ok, ^conn, 1}}
    end

    test "is not opened to a Mac that is not connected, or that drops before it answers", %{host: host} do
      assert {:error, :host_offline} = HostSocket.open_tcp(host.id, "tsk_1", 2)
      test_pid = self()

      spawn(fn ->
        {:ok, _owner} = Registry.register(HostRegistry, host.id, nil)
        send(test_pid, :registered)
        receive(do: ({:open_tcp, _from, _ref, _sandbox, _owner_ch} -> exit(:gone)))
      end)

      assert_receive :registered
      assert {:error, :host_offline} = HostSocket.open_tcp(host.id, "tsk_1", 2)
    end

    test "carries bytes both ways, acked, and never more than the window ahead of the Mac's acks", %{state: state} do
      {:push, _open, state} = HostSocket.handle_info({:open_tcp, self(), make_ref(), "tsk_1", 6}, state)

      assert {:push, [ack], state} =
               HostSocket.handle_in({<<1::32, 0::8, 0::64, "SSH-2.0-sshd">>, opcode: :binary}, state)

      assert [%{"t" => "ack", "ch" => 1, "stream" => 0, "offset" => 12}] = runner_frames([ack])
      assert_received {:mac_data, 6, "SSH-2.0-sshd"}

      # What comes again after a reconnect reaches the owner once.
      assert {:push, [_ack], state} = HostSocket.handle_in({<<1::32, 0::8, 8::64, "sshd\r\n">>, opcode: :binary}, state)
      assert_received {:mac_data, 6, "\r\n"}
      assert {:push, [_ack], state} = HostSocket.handle_in({<<1::32, 0::8, 0::64, "SSH">>, opcode: :binary}, state)
      refute_received {:mac_data, 6, _bytes}

      big = :binary.copy("k", 1_048_576 + 10)
      assert {:push, frames, state} = HostSocket.handle_info({:tcp_send, 1, big}, state)
      assert length(frames) == 16
      assert {:binary, <<1::32, 0::8, 0::64, _payload::binary-size(65_536)>>} = hd(frames)

      # An eof waits for what is queued before it.
      assert {:push, [], state} = HostSocket.handle_info({:tcp_eof, 1}, state)
      ack = Jason.encode!(%{"t" => "ack", "ch" => 1, "stream" => 0, "offset" => 1_048_576})

      assert {:push, [{:binary, <<1::32, 0::8, 1_048_576::64, "kkkkkkkkkk">>}, eof], state} =
               HostSocket.handle_in({ack, opcode: :text}, state)

      assert [%{"t" => "eof", "ch" => 1, "stream" => 0}] = runner_frames([eof])

      # An ack after the eof sends nothing more.
      ack = Jason.encode!(%{"t" => "ack", "ch" => 1, "stream" => 0, "offset" => 1_048_586})
      assert {:push, [], _state} = HostSocket.handle_in({ack, opcode: :text}, state)
    end

    test "hears the Mac's eof and close, and closes when its owner says", %{state: state} do
      {:push, _open, state} = HostSocket.handle_info({:open_tcp, self(), make_ref(), "tsk_1", 6}, state)
      {:push, _open, state} = HostSocket.handle_info({:open_tcp, self(), make_ref(), "tsk_1", 8}, state)

      assert {:ok, state} =
               HostSocket.handle_in({Jason.encode!(%{"t" => "eof", "ch" => 1, "stream" => 0}), opcode: :text}, state)

      assert_received {:mac_eof, 6}

      close = Jason.encode!(%{"t" => "close", "ch" => 1, "error" => "sshd exited"})
      assert {:ok, state} = HostSocket.handle_in({close, opcode: :text}, state)
      assert_received {:mac_closed, 6, "sshd exited"}

      assert {:push, [frame], state} = HostSocket.handle_info({:tcp_close, 2}, state)
      assert [%{"t" => "close", "ch" => 2}] = runner_frames([frame])

      # Nothing more goes either way on a channel that is closed.
      for message <- [
            %{"t" => "eof", "ch" => 1},
            %{"t" => "close", "ch" => 1},
            %{"t" => "ack", "ch" => 1, "stream" => 0, "offset" => 9}
          ],
          do: assert({:ok, ^state} = HostSocket.handle_in({Jason.encode!(message), opcode: :text}, state))

      for message <- [{:tcp_send, 2, "late"}, {:tcp_eof, 2}, {:tcp_close, 2}],
          do: assert({:ok, ^state} = HostSocket.handle_info(message, state))

      refute_received {:mac_eof, _ch}
      refute_received {:mac_closed, _ch, _error}
    end

    test "goes with its owner", %{state: state} do
      owner = spawn(fn -> :ok end)
      {:push, _open, state} = HostSocket.handle_info({:open_tcp, owner, make_ref(), "tsk_1", 6}, state)
      {:push, _open, state} = HostSocket.handle_info({:open_tcp, self(), make_ref(), "tsk_1", 8}, state)

      assert {:push, [frame], %HostSocket{chans: chans}} =
               HostSocket.handle_info({:DOWN, make_ref(), :process, owner, :normal}, state)

      assert [%{"t" => "close", "ch" => 1}] = runner_frames([frame])
      assert [2] = Map.keys(chans)
    end

    test "tells its owner when the Mac's connection drops", %{state: state} do
      {:push, _open, state} = HostSocket.handle_info({:open_tcp, self(), make_ref(), "tsk_1", 6}, state)
      assert :ok = HostSocket.terminate(:closed, state)
      assert_received {:mac_closed, 6, "The Mac's connection to Rail dropped."}
    end

    test "send, eof and close reach the connection that holds the channel" do
      conn = self()
      HostSocket.tcp_send(conn, 1, "bytes")
      HostSocket.tcp_eof(conn, 1)
      HostSocket.tcp_close(conn, 1)
      assert_received {:tcp_send, 1, "bytes"}
      assert_received {:tcp_eof, 1}
      assert_received {:tcp_close, 1}
    end
  end
end
