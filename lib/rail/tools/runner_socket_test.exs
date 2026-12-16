defmodule Rail.Tools.RunnerSocketTest do
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.FollowerRegistry
  alias Rail.Tools.HostRegistry
  alias Rail.Tools.RunnerRegistry
  alias Rail.Tools.RunnerSocket
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  setup do
    key = "RS#{System.unique_integer([:positive])}"

    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Socket",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main"
      })

    issue =
      %Issue{origin: :form}
      |> Issue.changeset(%{project_id: project.id, identifier: "#{key}-1", title: "Socket", state: :todo})
      |> Repo.insert!()

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          branch_name: "socket-1",
          checkout_path: "/tmp/#{key}/socket-1",
          scratch_path: "/tmp/#{key}/scratch"
        },
        project.id
      )
      |> Repo.insert!()

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        stage: :engineer,
        cli: :claude,
        name: "Engineer",
        model: "claude-socket",
        system_prompt: "Build it."
      })

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    token = "token-#{key}"

    sandbox =
      Repo.insert!(%Sandbox{
        task_id: task.id,
        image: "rail-sandbox:latest",
        volume: "rail-#{key}",
        status: :starting,
        container_id: "c-#{key}",
        token_hash: :crypto.hash(:sha256, token)
      })

    live =
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: task.id,
        sandbox_id: sandbox.id,
        stream_path: "/dev/null",
        status: :running,
        started_at: DateTime.utc_now()
      })

    settled =
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: task.id,
        sandbox_id: sandbox.id,
        stream_path: "/dev/null",
        status: :finished,
        started_at: DateTime.utc_now()
      })

    stub(Rail.Git, :checkout_params, fn _project, %Task{checkout_path: path} -> {:ok, %{"path" => path}} end)
    File.mkdir_p!(Task.repo_path(task))
    on_exit(fn -> File.rm_rf("/tmp/#{key}") end)

    {:ok, state} =
      RunnerSocket.connect([{"x-rail-sandbox-token", token}, {"x-rail-runner", "1.2.3"}])

    %{
      live: live,
      project: project,
      run: run,
      sandbox: sandbox,
      settled: settled,
      state: state,
      task: task,
      token: token
    }
  end

  test "a token for no live sandbox, or none at all, is refused before the socket opens", %{
    sandbox: sandbox,
    token: token
  } do
    assert :error = RunnerSocket.connect([{"x-rail-sandbox-token", "nope"}])
    assert :error = RunnerSocket.connect([])

    assert :error = RunnerSocket.connect([{"x-rail-sandbox-token", token}], {:access, "dishbooks-mac-mini.access"})

    Repo.update!(Sandbox.changeset(sandbox, %{status: :stopped}))
    assert :error = RunnerSocket.connect([{"x-rail-sandbox-token", token}])
  end

  test "the connection is found by its sandbox, and a newer one for the same sandbox takes its place", %{
    sandbox: sandbox,
    state: state
  } do
    assert RunnerSocket.whereis(sandbox.id) == nil
    test_pid = self()

    old =
      spawn(fn ->
        {:ok, _state} = RunnerSocket.init(state)
        send(test_pid, :registered)
        Process.sleep(:infinity)
      end)

    assert_receive :registered
    assert RunnerSocket.whereis(sandbox.id) == old

    assert {:ok, _state} = RunnerSocket.init(state)
    refute Process.alive?(old)
    assert RunnerSocket.whereis(sandbox.id) == self()
  end

  test "hello is welcomed, and the task is checked out before anything else goes in", %{sandbox: sandbox, state: state} do
    {:ok, state} = RunnerSocket.init(state)

    assert {:push, [{:text, welcome}, {:text, call}], %RunnerSocket{ready?: false}} =
             runner_hello(state, [])

    assert %{"t" => "welcome", "window" => 1_048_576, "ping_ms" => 20_000} = Jason.decode!(welcome)
    assert %{"t" => "call", "method" => "checkout", "params" => %{"path" => "/tmp/" <> _path}} = Jason.decode!(call)
    assert %Sandbox{connected_at: %DateTime{}, runner_version: "1.2.3", status: :starting} = Repo.reload!(sandbox)
  end

  test "once checked out, a process Rail settled is stopped and let go, and a Follower of one it holds hears", %{
    live: live,
    sandbox: sandbox,
    settled: %OsProcess{id: settled_id} = settled,
    state: state
  } do
    {:ok, _owner} = Registry.register(FollowerRegistry, live.id, nil)

    {:push, _frames, state} =
      runner_hello(state, [%{"id" => settled.id, "state" => "running"}, %{"id" => live.id, "state" => "running"}])

    assert {:push, frames, %RunnerSocket{ready?: true}} = runner_reply(state, "c1", %{"ok" => true, "result" => %{}})

    assert [%{"t" => "signal", "id" => ^settled_id, "signal" => "KILL"}, %{"t" => "done", "id" => ^settled_id}] =
             runner_frames(frames)

    conn = self()
    assert_received {:runner_up, ^conn}
    assert %Sandbox{status: :running, ready_at: %DateTime{}} = Repo.reload!(sandbox)
  end

  test "a settled process the runner already saw exit is only let go", %{settled: settled, state: state} do
    {:push, _frames, state} = runner_hello(state, [%{"id" => settled.id, "state" => "exited"}])
    assert {:push, frames, _state} = runner_reply(state, "c1", %{"ok" => true})
    assert [%{"t" => "done"}] = runner_frames(frames)
  end

  test "a checkout that stays behind Rail's branch to keep its work says so, and is ready all the same", %{
    state: state
  } do
    {:push, _frames, state} = runner_hello(state, [])
    result = %{"created" => false, "head" => "abc", "kept" => "conflicts", "paths" => ["a.ex"]}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:push, _frames, %RunnerSocket{ready?: true}} =
                 runner_reply(state, "c1", %{"ok" => true, "result" => result})
      end)

    assert log =~ ~s|kept its checkout behind Rail's branch (conflicts): ["a.ex"]|
  end

  test "a Follower that asks before the checkout is done is answered once it is", %{
    live: %OsProcess{id: id} = live,
    state: state
  } do
    {:push, _frames, state} = runner_hello(state, [%{"id" => live.id, "state" => "running"}])
    assert {:ok, state} = RunnerSocket.handle_info({:follow, self(), live.id, 10, 2, nil}, state)
    assert {:push, frames, _state} = runner_reply(state, "c1", %{"ok" => true})
    assert [%{"t" => "resume", "id" => ^id, "ch" => 1, "out" => 10, "err" => 2}] = runner_frames(frames)
  end

  test "a task whose checkout Rail cannot describe fails what waits on it, and starts nothing", %{state: state} do
    stub(Rail.Git, :checkout_params, fn _project, _task -> {:error, "/w/.env: permission denied"} end)
    {:ok, state} = RunnerSocket.handle_info({:follow, self(), "proc_early", 0, 0, nil}, state)

    assert {:push, [{:text, welcome}], %RunnerSocket{ready?: false}} = runner_hello(state, [])
    assert %{"t" => "welcome"} = Jason.decode!(welcome)

    assert_received {:runner_failed, "proc_early",
                     "Could not check the task out in its sandbox: /w/.env: permission denied"}
  end

  test "a checkout that fails fails every process waiting on it, and any that asks after", %{
    live: live,
    state: state
  } do
    {:push, _frames, state} = runner_hello(state, [])
    {:ok, state} = RunnerSocket.handle_info({:follow, self(), live.id, 0, 0, nil}, state)

    assert {:ok, state} = runner_reply(state, "c1", %{"ok" => false, "error" => "no such branch"})
    assert_received {:runner_failed, _id, "Could not check the task out in its sandbox: no such branch"}

    assert {:ok, _state} = RunnerSocket.handle_info({:follow, self(), "proc_later", 0, 0, nil}, state)
    assert_received {:runner_failed, "proc_later", "Could not check the task out" <> _rest}
  end

  test "a process the runner does not hold starts from its exec, or is lost without one", %{state: state} do
    state = runner_ready(state, [])
    exec = %{"argv" => ["true"], "env" => %{}, "cwd" => "/w", "files" => [], "stdin" => nil, "stderr" => "merge"}

    assert {:push, frames, state} = RunnerSocket.handle_info({:follow, self(), "proc_new", 0, 0, exec}, state)

    assert [%{"t" => "exec", "id" => "proc_new", "ch" => 1, "argv" => ["true"], "stderr" => "merge"}] =
             runner_frames(frames)

    assert {:push, frames, state} = RunnerSocket.handle_info({:follow, self(), "proc_new", 0, 0, exec}, state)
    assert [%{"t" => "resume", "ch" => 3}] = runner_frames(frames)

    assert {:push, [], _state} = RunnerSocket.handle_info({:follow, self(), "proc_gone", 0, 0, nil}, state)
    assert_received {:runner_lost, "proc_gone"}
  end

  test "a process's output goes to its Follower, and what the Follower says is safe goes back", %{
    live: %OsProcess{id: id},
    state: state
  } do
    state = runner_ready(state, [%{"id" => id, "state" => "running"}])
    {:push, _resume, state} = RunnerSocket.handle_info({:follow, self(), id, 0, 0, nil}, state)

    assert {:ok, state} = RunnerSocket.handle_in({<<1::32, 1::8, 0::64, "line\n">>, opcode: :binary}, state)
    assert_received {:runner_data, ^id, 1, 0, "line\n"}

    assert {:push, frames, state} = RunnerSocket.handle_info({:ack_proc, id, 1, 5}, state)
    assert [%{"t" => "ack", "ch" => 1, "stream" => 1, "offset" => 5}] = runner_frames(frames)

    assert {:ok, _state} = runner_message(state, %{"t" => "started", "id" => id, "pid" => 42})
    assert_received {:runner_started, ^id, 42}

    assert {:ok, _state} =
             runner_message(state, %{
               "t" => "exit",
               "id" => id,
               "code" => -1,
               "signal" => "KILL",
               "oom" => true,
               "out" => 5,
               "err" => 0
             })

    assert_received {:runner_exit, ^id, %{code: 137, oom: true, out: 5, err: 0}}

    assert {:ok, _state} = runner_message(state, %{"t" => "exit", "id" => id, "code" => 3, "signal" => nil})
    assert_received {:runner_exit, ^id, %{code: 3, oom: false}}

    assert {:push, frames, %RunnerSocket{procs: procs} = state} = RunnerSocket.handle_info({:done, id}, state)
    assert [%{"t" => "done", "id" => ^id}] = runner_frames(frames)
    assert Enum.empty?(procs)

    assert {:ok, _state} = RunnerSocket.handle_in({<<1::32, 1::8, 5::64, "more">>, opcode: :binary}, state)
    refute_received {:runner_data, _id, _stream, _offset, _bytes}
    assert {:ok, _state} = RunnerSocket.handle_info({:ack_proc, id, 1, 9}, state)
  end

  test "an exit nobody follows is let go when Rail settled it, and kept for Boot when not", %{
    live: live,
    settled: settled,
    state: state
  } do
    state = runner_ready(state, [])
    assert {:push, frames, _state} = runner_message(state, %{"t" => "exit", "id" => settled.id, "code" => 0})
    assert [%{"t" => "done"}] = runner_frames(frames)
    assert {:ok, _state} = runner_message(state, %{"t" => "exit", "id" => live.id, "code" => 0})
    assert {:ok, _state} = runner_message(state, %{"t" => "started", "id" => live.id, "pid" => 7})
    refute_received {:runner_started, _id, _pid}
  end

  test "a Follower that goes away is forgotten", %{live: %OsProcess{id: id}, state: state} do
    state = runner_ready(state, [%{"id" => id, "state" => "running"}])
    follower = spawn(fn -> :ok end)
    {:push, _frames, state} = RunnerSocket.handle_info({:follow, follower, id, 0, 0, nil}, state)

    assert {:ok, %RunnerSocket{procs: procs, chans: chans}} =
             RunnerSocket.handle_info({:DOWN, make_ref(), :process, follower, :normal}, state)

    assert Enum.empty?(procs) and chans == %{}
  end

  test "calls wait for the runner's reply", %{sandbox: sandbox, state: state} do
    assert {:error, :not_running} = RunnerSocket.call(sandbox.id, "sync", %{})

    ref = make_ref()
    assert {:ok, not_ready} = RunnerSocket.handle_info({:call, self(), ref, "sync", %{}}, state)
    assert_received {^ref, {:error, :not_running}}

    state = runner_ready(not_ready, [])
    assert {:push, [frame], state} = RunnerSocket.handle_info({:call, self(), ref, "sync", %{"path" => "/w"}}, state)
    assert [%{"t" => "call", "id" => "c2", "method" => "sync", "params" => %{"path" => "/w"}}] = runner_frames([frame])

    assert {:ok, state} = runner_reply(state, "c2", %{"ok" => true, "result" => %{"head" => "abc"}})
    assert_received {^ref, {:ok, %{"head" => "abc"}}}

    {:push, _frame, state} = RunnerSocket.handle_info({:call, self(), ref, "status", %{}}, state)
    assert {:ok, state} = runner_reply(state, "c3", %{"ok" => false, "error" => "no such checkout"})
    assert_received {^ref, {:error, "no such checkout"}}

    assert {:ok, _state} = runner_reply(state, "c99", %{"ok" => true})
  end

  test "a call is answered by the connection, and not waited on past its timeout or the connection's end", %{
    sandbox: sandbox
  } do
    test_pid = self()

    conn =
      spawn(fn ->
        Registry.register(RunnerRegistry, sandbox.id, nil)
        send(test_pid, :registered)

        receive do
          {:call, from, ref, "sync", _params} -> send(from, {ref, {:ok, %{"head" => "abc"}}})
        end

        receive do
          {:call, _from, _ref, "slow", _params} -> receive(do: (:never -> :ok))
        end
      end)

    assert_receive :registered
    assert {:ok, %{"head" => "abc"}} = RunnerSocket.call(sandbox.id, "sync", %{})
    assert {:error, :timeout} = RunnerSocket.call(sandbox.id, "slow", %{}, 10)
    Process.exit(conn, :kill)

    spawn(fn ->
      Registry.register(RunnerRegistry, sandbox.id, nil)
      send(test_pid, :registered)
      receive(do: ({:call, _from, _ref, _method, _params} -> exit(:boom)))
    end)

    assert_receive :registered
    assert {:error, :not_running} = RunnerSocket.call(sandbox.id, "sync", %{})
  end

  test "signals reach a connected runner, and are nothing without one", %{sandbox: sandbox, state: state} do
    assert :ok = RunnerSocket.signal(sandbox.id, "proc_a", "TERM")
    refute_received {:signal, _id, _signal}

    {:ok, state} = RunnerSocket.init(state)
    assert :ok = RunnerSocket.signal(sandbox.id, "proc_a", "TERM")
    assert_received {:signal, "proc_a", "TERM"} = message

    assert {:push, frames, _state} = RunnerSocket.handle_info(message, state)
    assert [%{"t" => "signal", "id" => "proc_a", "signal" => "TERM"}] = runner_frames(frames)
  end

  test "a commit to sign is signed by Rail and the signature sent back", %{state: state, task: %Task{id: task_id}} do
    stub(Rail.Git, :sign_commit, fn %Task{id: ^task_id}, "tree abc\n" -> {:ok, "-----BEGIN SSH SIGNATURE-----"} end)

    assert {:ok, state} = runner_message(state, %{"t" => "sign", "id" => "s1", "payload" => Base.encode64("tree abc\n")})
    assert_receive {:signed, "s1", {:ok, signature}} = signed
    assert signature =~ "SSH SIGNATURE"
    assert {:push, frames, _state} = RunnerSocket.handle_info(signed, state)
    assert [%{"t" => "signed", "id" => "s1", "signature" => "-----BEGIN SSH SIGNATURE-----"}] = runner_frames(frames)

    assert {:ok, state} = runner_message(state, %{"t" => "sign", "id" => "s2", "payload" => "%%%"})
    assert_receive {:signed, "s2", {:error, "the payload is not base64"}} = refused
    assert {:push, frames, _state} = RunnerSocket.handle_info(refused, state)
    assert [%{"t" => "signed", "id" => "s2", "error" => "the payload is not base64"}] = runner_frames(frames)
  end

  test "a git channel is bridged to the service Rail runs on the task's repo", %{state: state} do
    stub(Rail.Git, :git_service, fn %Task{}, "git-upload-pack" -> {System.find_executable("cat"), [], %{"A" => "1"}} end)

    assert {:ok, state} =
             runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "git", "service" => "git-upload-pack"})

    assert {:push, [{:text, ack}], state} =
             RunnerSocket.handle_in({<<2::32, 0::8, 0::64, "0009want\n">>, opcode: :binary}, state)

    assert %{"t" => "ack", "ch" => 2, "stream" => 0, "offset" => 9} = Jason.decode!(ack)

    %{port: port} = state.chans[2]
    assert_receive {^port, {:data, "0009want\n"}} = data
    assert {:push, [{:binary, <<2::32, 0::8, 0::64, "0009want\n">>}], state} = RunnerSocket.handle_info(data, state)

    assert {:push, [], state} =
             RunnerSocket.handle_info({port, {:exit_status, 0}}, %{
               state
               | chans: Map.update!(state.chans, 2, &%{&1 | queue: "x", sent: 1_048_576})
             })

    assert {:push, [{:binary, <<2::32, 0::8, 1_048_576::64, "x">>}, {:text, close}], %RunnerSocket{chans: chans} = state} =
             runner_message(state, %{"t" => "ack", "ch" => 2, "stream" => 0, "offset" => 1_048_576})

    assert %{"t" => "close", "ch" => 2, "code" => 0} = Jason.decode!(close)
    assert Enum.empty?(chans)

    assert {:ok, _state} = RunnerSocket.handle_info({port, {:data, "late"}}, state)
    assert {:ok, _state} = RunnerSocket.handle_info({port, {:exit_status, 0}}, state)
    assert {:ok, _state} = runner_message(state, %{"t" => "ack", "ch" => 2, "stream" => 0, "offset" => 1})
  end

  test "a git service's output past the runner's window waits for its ack", %{state: state} do
    stub(Rail.Git, :git_service, fn %Task{}, _service -> {System.find_executable("cat"), [], %{}} end)
    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "git", "service" => "git-upload-pack"})
    %{port: port} = state.chans[2]

    big = :binary.copy("a", 1_048_576 + 10)

    assert {:push, frames, %RunnerSocket{chans: %{2 => %{queue: "aaaaaaaaaa"}}} = state} =
             RunnerSocket.handle_info({port, {:data, big}}, state)

    assert length(frames) == 16

    assert {:push, [{:binary, <<2::32, 0::8, 1_048_576::64, rest::binary>>}], _state} =
             runner_message(state, %{"t" => "ack", "ch" => 2, "stream" => 0, "offset" => 65_536})

    assert byte_size(rest) == 10
  end

  test "a push reaches receive-pack only once Rail allowed every ref it updates", %{state: state} do
    stub(Rail.Git, :git_service, fn %Task{}, "git-receive-pack" -> {System.find_executable("cat"), [], %{}} end)

    stub(Rail.Git, :check_push_refs, fn %Task{}, updates ->
      if Enum.all?(updates, fn {_old, _new, ref} -> ref == "refs/heads/socket-1" end),
        do: :ok,
        else: {:error, updates |> hd() |> elem(2)}
    end)

    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "git", "service" => "git-receive-pack"})
    shallow = pkt_line("shallow #{String.duplicate("1", 40)}\n")
    command = pkt_line("#{String.duplicate("0", 40)} #{String.duplicate("a", 40)} refs/heads/socket-1\0report-status\n")
    push = shallow <> command <> "0000PACK"
    <<first::binary-size(10), second::binary>> = push

    assert {:push, [_ack], state} =
             RunnerSocket.handle_in({<<2::32, 0::8, 0::64, first::binary>>, opcode: :binary}, state)

    refute_receive {_port, {:data, _bytes}}, 50

    assert {:push, [_ack], state} =
             RunnerSocket.handle_in({<<2::32, 0::8, 10::64, second::binary>>, opcode: :binary}, state)

    assert_receive {_port, {:data, data}}
    assert String.ends_with?(push, data)

    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 4, "kind" => "git", "service" => "git-receive-pack"})
    refused = pkt_line("#{String.duplicate("0", 40)} #{String.duplicate("a", 40)} refs/heads/main\n") <> "0000"

    assert {:push, [{:text, close}], state} =
             RunnerSocket.handle_in({<<4::32, 0::8, 0::64, refused::binary>>, opcode: :binary}, state)

    assert %{"t" => "close", "ch" => 4, "error" => "Rail takes pushes to its branch" <> _rest} = Jason.decode!(close)
    refute Map.has_key?(state.chans, 4)

    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 8, "kind" => "git", "service" => "git-receive-pack"})

    assert {:push, [_ack], %RunnerSocket{chans: %{8 => %{commands: "00"}}} = state} =
             RunnerSocket.handle_in({<<8::32, 0::8, 0::64, "00">>, opcode: :binary}, state)

    for garbage <- ["zzzz", "0003", pkt_line("one two\n") <> "0000"] do
      {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 6, "kind" => "git", "service" => "git-receive-pack"})

      assert {:push, [{:text, close}], _state} =
               RunnerSocket.handle_in({<<6::32, 0::8, 0::64, garbage::binary>>, opcode: :binary}, state)

      assert %{"error" => "Rail takes pushes" <> _rest} = Jason.decode!(close)
    end
  end

  test "a git channel whose repository Rail's disk lost makes it again first, holding what the runner sends", %{
    state: state,
    task: %Task{id: task_id} = task
  } do
    File.rm_rf!(Task.repo_path(task))
    test_pid = self()

    stub(Rail.Git, :get_or_create_checkout, fn _project, %Task{id: ^task_id} = task ->
      File.mkdir_p!(Task.repo_path(task))
      send(test_pid, :made)
      {:ok, task.checkout_path}
    end)

    stub(Rail.Git, :git_service, fn %Task{}, _service -> {System.find_executable("cat"), [], %{}} end)

    assert {:ok, %RunnerSocket{chans: %{2 => %{restoring: "git-upload-pack"}}} = state} =
             runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "git", "service" => "git-upload-pack"})

    assert {:ok, state} = RunnerSocket.handle_in({<<2::32, 0::8, 0::64, "0009want\n">>, opcode: :binary}, state)
    assert {:ok, state} = RunnerSocket.handle_in({<<2::32, 0::8, 9::64, "0000">>, opcode: :binary}, state)

    assert_receive :made
    assert_receive {:git_repo, 2, {:ok, _checkout}} = made
    assert {:push, frames, %RunnerSocket{chans: %{2 => %{port: port}}}} = RunnerSocket.handle_info(made, state)
    assert [%{"t" => "ack", "offset" => 9}, %{"t" => "ack", "offset" => 13}] = runner_frames(frames)

    assert_receive {^port, {:data, first}}
    rest = if first == "0009want\n0000", do: "", else: receive(do: ({^port, {:data, more}} -> more))
    assert first <> rest == "0009want\n0000"

    File.rm_rf!(Task.repo_path(task))
    stub(Rail.Git, :check_push_refs, fn %Task{}, [{_old, _new, ref}] -> {:error, ref} end)
    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 4, "kind" => "git", "service" => "git-receive-pack"})
    refused = pkt_line("#{String.duplicate("0", 40)} #{String.duplicate("a", 40)} refs/heads/main\n") <> "0000"
    {:ok, state} = RunnerSocket.handle_in({<<4::32, 0::8, 0::64, refused::binary>>, opcode: :binary}, state)
    offset = byte_size(refused)
    {:ok, state} = RunnerSocket.handle_in({<<4::32, 0::8, offset::64, "PACK">>, opcode: :binary}, state)

    assert_receive {:git_repo, 4, {:ok, _checkout}} = made
    assert {:push, frames, %RunnerSocket{chans: chans}} = RunnerSocket.handle_info(made, state)
    assert [%{"t" => "close", "ch" => 4, "error" => "Rail takes pushes" <> _rest}] = runner_frames(frames)
    refute Map.has_key?(chans, 4)
  end

  test "a lost repository Rail cannot make again closes the git channel with git's remote error", %{
    state: state,
    task: task
  } do
    File.rm_rf!(Task.repo_path(task))

    stub(Rail.Git, :get_or_create_checkout, fn _project, %Task{} ->
      raise File.Error, reason: :enospc, action: "make directory", path: "/srv/rail/tasks"
    end)

    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 4, "kind" => "git", "service" => "git-upload-pack"})
    assert_receive {:git_repo, 4, {:error, "could not make directory" <> _rest}} = raised
    assert {:push, [{:binary, _err}, {:text, close}], state} = RunnerSocket.handle_info(raised, state)
    assert %{"t" => "close", "ch" => 4, "error" => "Rail lost the task's repository" <> _rest} = Jason.decode!(close)

    stub(Rail.Git, :get_or_create_checkout, fn _project, %Task{} -> {:error, :timeout} end)
    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 6, "kind" => "git", "service" => "git-upload-pack"})
    assert_receive {:git_repo, 6, {:error, :timeout}} = timed_out
    assert {:push, [{:binary, _err}, {:text, close}], state} = RunnerSocket.handle_info(timed_out, state)
    assert %{"error" => "Rail lost the task's repository and could not make it again: :timeout"} = Jason.decode!(close)

    stub(Rail.Git, :get_or_create_checkout, fn _project, %Task{} -> {:error, "origin is unreachable"} end)

    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "git", "service" => "git-receive-pack"})
    assert_receive {:git_repo, 2, {:error, "origin is unreachable"}} = failed

    assert {:push, [{:binary, <<2::32, 0::8, 0::64, err::binary>>}, {:text, close}], %RunnerSocket{chans: chans}} =
             RunnerSocket.handle_info(failed, state)

    error = "Rail lost the task's repository and could not make it again: origin is unreachable"
    assert runner_git_error(err) == error
    assert %{"t" => "close", "ch" => 2, "error" => ^error} = Jason.decode!(close)
    assert Enum.empty?(chans)
  end

  test "a git service that exits before answering tells git why, and a lost repository's channel closed early is let go",
       %{state: state, task: task} do
    stub(Rail.Git, :git_service, fn %Task{}, _service -> {System.find_executable("false"), [], %{}} end)
    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "git", "service" => "git-upload-pack"})
    %{port: port} = state.chans[2]
    assert_receive {^port, {:exit_status, 1}} = exited

    assert {:push, [{:binary, <<2::32, 0::8, 0::64, err::binary>>}, {:text, close}], state} =
             RunnerSocket.handle_info(exited, state)

    assert runner_git_error(err) == "Rail's git-upload-pack on the task's repository exited with 1 before answering."
    assert %{"t" => "close", "ch" => 2, "code" => 1} = Jason.decode!(close)

    File.rm_rf!(Task.repo_path(task))
    stub(Rail.Git, :get_or_create_checkout, fn _project, %Task{} = task -> {:ok, task.checkout_path} end)
    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 4, "kind" => "git", "service" => "git-upload-pack"})
    assert {:ok, %RunnerSocket{chans: chans} = state} = runner_message(state, %{"t" => "close", "ch" => 4})
    assert Enum.empty?(chans)
    assert_receive {:git_repo, 4, {:ok, _checkout}} = late
    assert {:ok, ^state} = RunnerSocket.handle_info(late, state)
  end

  test "a channel the runner closes, or one of a kind Rail has not yet, is let go", %{state: state} do
    stub(Rail.Git, :git_service, fn %Task{}, _service -> {System.find_executable("cat"), [], %{}} end)
    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "git", "service" => "git-upload-pack"})
    %{port: port} = state.chans[2]

    assert {:ok, state} = runner_message(state, %{"t" => "close", "ch" => 2})
    refute Port.info(port)
    assert {:ok, state} = runner_message(state, %{"t" => "close", "ch" => 2})

    assert {:push, frames, state} = runner_message(state, %{"t" => "open", "ch" => 4, "kind" => "mcp"})
    assert [%{"t" => "close", "ch" => 4, "error" => "unsupported"}] = runner_frames(frames)

    assert {:ok, ^state} = runner_message(state, %{"t" => "eof", "ch" => 4, "stream" => 0})
    assert {:ok, ^state} = RunnerSocket.handle_in({<<9::32, 0::8, 0::64, "x">>, opcode: :binary}, state)
    assert {:ok, ^state} = RunnerSocket.handle_info(:unexpected, state)
    assert {:ok, ^state} = runner_message(state, %{"t" => "news"})
    assert {:ok, ^state} = RunnerSocket.handle_control({"ping", opcode: :ping}, state)
  end

  test "an HTTP request is held until its eof, answered by a process of its own, and sent back within the window", %{
    state: state
  } do
    open = %{"t" => "open", "ch" => 2, "kind" => "mcp", "method" => "POST", "path" => "/mcp", "headers" => %{}}
    {:ok, state} = runner_message(state, open)

    assert {:push, [{:text, ack}], state} =
             RunnerSocket.handle_in({<<2::32, 0::8, 0::64, "{}">>, opcode: :binary}, state)

    assert %{"t" => "ack", "ch" => 2, "offset" => 2} = Jason.decode!(ack)
    assert {:ok, state} = runner_message(state, %{"t" => "eof", "ch" => 2, "stream" => 0})
    assert [{pid, 2}] = Map.to_list(state.http_pids)

    assert_receive {:http_head, 2, 401, headers} = head
    assert {:push, [{:text, head_frame}], state} = RunnerSocket.handle_info(head, state)

    assert %{"t" => "head", "ch" => 2, "status" => 401, "headers" => %{"content-type" => ["application/json"]}} =
             Jason.decode!(head_frame)

    assert headers == [{"content-type", ["application/json"]}]
    assert_receive {:http_body, 2, body} = data
    assert {:push, [{:binary, <<2::32, 0::8, 0::64, ^body::binary>>}], state} = RunnerSocket.handle_info(data, state)
    assert_receive {:http_end, 2} = done
    assert {:push, [{:text, close}], state} = RunnerSocket.handle_info(done, state)
    assert %{"t" => "close", "ch" => 2} = close = Jason.decode!(close)
    refute Map.has_key?(close, "code")
    refute Map.has_key?(state.chans, 2)

    assert_receive {:DOWN, _ref, :process, ^pid, :normal} = down
    none = %{}
    assert {:ok, %RunnerSocket{http_pids: ^none} = state} = RunnerSocket.handle_info(down, state)

    for message <- [{:http_head, 2, 200, []}, {:http_body, 2, "x"}, {:http_end, 2}] do
      assert {:ok, ^state} = RunnerSocket.handle_info(message, state)
    end
  end

  test "an HTTP request over its limit, closed by the runner, or whose process died is let go", %{state: state} do
    open = %{"t" => "open", "ch" => 2, "kind" => "claude", "method" => "POST", "path" => "/v1/messages"}
    {:ok, state} = runner_message(state, open)
    full = put_in(state.chans[2].size, 64 * 1_048_576)

    assert {:push, [{:text, close}], full} = RunnerSocket.handle_in({<<2::32, 0::8, 0::64, "x">>, opcode: :binary}, full)
    assert %{"t" => "close", "ch" => 2, "error" => "The request is over 64 MiB."} = Jason.decode!(close)
    refute Map.has_key?(full.chans, 2)

    busy = spawn(fn -> Process.sleep(:infinity) end)
    ref = Process.monitor(busy)
    state = %{state | http_pids: %{busy => 2}, chans: Map.update!(state.chans, 2, &%{&1 | body: nil})}
    assert {:ok, state} = runner_message(state, %{"t" => "close", "ch" => 2})
    assert_receive {:DOWN, ^ref, :process, ^busy, :killed}
    refute Map.has_key?(state.chans, 2)

    {:ok, state} = runner_message(state, open)
    {:ok, state} = runner_message(state, %{"t" => "eof", "ch" => 2, "stream" => 0})
    assert_receive {:http_head, 2, 401, _headers}
    assert_receive {:http_end, 2}
    assert_receive {:DOWN, _ref, :process, _pid, :normal}
    state = %{state | http_pids: %{}, chans: Map.delete(state.chans, 2)}

    {:ok, state} = runner_message(state, open)
    {:ok, state} = runner_message(state, %{"t" => "eof", "ch" => 2, "stream" => 0})
    [{pid, 2}] = Map.to_list(state.http_pids)
    Process.exit(pid, :kill)
    assert {:push, [{:text, close}], state} = RunnerSocket.handle_info({:DOWN, make_ref(), :process, pid, :killed}, state)
    assert %{"t" => "close", "ch" => 2, "error" => "Rail failed answering the request"} = Jason.decode!(close)
    refute Map.has_key?(state.chans, 2)

    busy = spawn(fn -> Process.sleep(:infinity) end)
    ref = Process.monitor(busy)
    assert :ok = RunnerSocket.terminate(:closed, %{state | http_pids: %{busy => 4}})
    assert_receive {:DOWN, ^ref, :process, ^busy, :killed}
  end

  test "a connection that ends tells each Follower, and closes the git it bridged", %{
    live: %OsProcess{id: id},
    state: state
  } do
    stub(Rail.Git, :git_service, fn %Task{}, _service -> {System.find_executable("cat"), [], %{}} end)
    state = runner_ready(state, [%{"id" => id, "state" => "running"}])
    {:push, _frames, state} = RunnerSocket.handle_info({:follow, self(), id, 0, 0, nil}, state)
    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "git", "service" => "git-upload-pack"})
    %{port: port} = state.chans[2]

    {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 4, "kind" => "git", "service" => "git-upload-pack"})
    Port.close(state.chans[4].port)
    assert :ok = RunnerSocket.terminate(:closed, state)
    assert_received {:runner_down, ^id}
    refute Port.info(port)
  end

  test "a devtools channel Rail opens carries a handler's bytes to the sandbox's browser and back", %{
    sandbox: sandbox,
    state: state
  } do
    handler = self()
    assert {:error, :not_running} = RunnerSocket.open_devtools(sandbox.id, handler, 9222)
    assert {:ok, ^state} = RunnerSocket.handle_info({:open_devtools, self(), :not_yet, handler, 9222}, state)
    assert_received {:not_yet, {:error, :not_running}}

    state = runner_ready(state, [])

    assert {:push, [{:text, open}], state} =
             RunnerSocket.handle_info({:open_devtools, self(), :ref, handler, 9222}, state)

    assert_received {:ref, {:ok, conn, ch}}
    assert conn == self()
    assert %{"t" => "open", "ch" => ^ch, "kind" => "devtools", "port" => 9222} = Jason.decode!(open)

    assert {:push, [{:binary, <<^ch::32, 0::8, 0::64, "GET /">>}], state} =
             RunnerSocket.handle_info({:devtools_send, ch, "GET /"}, state)

    assert {:push, [{:text, ack}], state} =
             RunnerSocket.handle_in({<<ch::32, 0::8, 0::64, "HTTP/1.1">>, opcode: :binary}, state)

    assert %{"t" => "ack", "ch" => ^ch, "offset" => 8} = Jason.decode!(ack)
    assert_received {:devtools_data, ^ch, "HTTP/1.1"}

    assert {:push, [{:text, close}], state} = runner_message(state, %{"t" => "eof", "ch" => ch, "stream" => 0})
    assert %{"t" => "close", "ch" => ^ch} = Jason.decode!(close)
    assert_received {:devtools_closed, ^ch}
    refute Map.has_key?(state.chans, ch)

    {:push, _open, state} = RunnerSocket.handle_info({:open_devtools, self(), :a, handler, 9222}, state)
    assert_received {:a, {:ok, _conn, a}}
    assert {:ok, state} = runner_message(state, %{"t" => "close", "ch" => a})
    assert_received {:devtools_closed, ^a}

    {:push, _open, state} = RunnerSocket.handle_info({:open_devtools, self(), :b, handler, 9222}, state)
    assert_received {:b, {:ok, _conn, b}}
    assert {:push, [{:text, closed}], state} = RunnerSocket.handle_info({:devtools_close, b}, state)
    assert %{"t" => "close", "ch" => ^b} = Jason.decode!(closed)

    for message <- [{:devtools_send, b, "late"}, {:devtools_close, b}],
        do: assert({:ok, ^state} = RunnerSocket.handle_info(message, state))

    gone = spawn(fn -> :ok end)
    {:push, _open, state} = RunnerSocket.handle_info({:open_devtools, self(), :c, gone, 9222}, state)
    assert_received {:c, {:ok, _conn, c}}

    assert {:push, [{:text, closed}], state} =
             RunnerSocket.handle_info({:DOWN, make_ref(), :process, gone, :normal}, state)

    assert %{"t" => "close", "ch" => ^c} = Jason.decode!(closed)

    {:push, _open, state} = RunnerSocket.handle_info({:open_devtools, self(), :d, handler, 9222}, state)
    assert_received {:d, {:ok, _conn, d}}
    assert :ok = RunnerSocket.terminate(:closed, state)
    assert_received {:devtools_closed, ^d}

    asking = Elixir.Task.async(fn -> RunnerSocket.open_devtools(sandbox.id, handler, 9222) end)
    assert_receive {:open_devtools, from, ref, ^handler, 9222}
    send(from, {ref, {:ok, self(), 3}})
    assert {:ok, _conn, 3} = Elixir.Task.await(asking)

    owner = self()

    spawn(fn ->
      {:ok, _owner} = Registry.register(RunnerRegistry, "sbx_going", nil)
      send(owner, :registered)
      receive(do: ({:open_devtools, _from, _ref, _handler, _port} -> :ok))
    end)

    assert_receive :registered
    assert {:error, :not_running} = RunnerSocket.open_devtools("sbx_going", handler, 9222)
  end

  describe "a pass's sandbox" do
    setup %{project: project} do
      {:ok, backend} =
        Tools.create_backend(system_scope(), %{name: :claude, executable_path: "/usr/bin/true", label: project.key})

      token = "pass-#{System.unique_integer([:positive])}"

      sandbox =
        %Sandbox{project_id: project.id, backend_id: backend.id}
        |> Sandbox.pass_changeset(%{
          image: "rail-sandbox:latest",
          status: :starting,
          token_hash: :crypto.hash(:sha256, token)
        })
        |> Repo.insert!()

      {:ok, state} = RunnerSocket.connect([{"x-rail-sandbox-token", token}])
      %{pass_sandbox: sandbox, pass_state: state}
    end

    test "is ready on its hello with nothing to check out: its image carries its checkout", %{
      pass_sandbox: sandbox,
      pass_state: state
    } do
      assert %RunnerSocket{task_id: nil, pass: %{}} = state
      assert {:push, [{:text, welcome}], state} = runner_hello(state, [])
      assert %{"t" => "welcome"} = Jason.decode!(welcome)
      assert %RunnerSocket{ready?: true} = state
      assert %Sandbox{status: :running, ready_at: %DateTime{}} = Repo.reload!(sandbox)
    end

    test "has no repository of Rail's, nothing Rail signs, and no Mac", %{pass_state: state} do
      {:push, _welcome, state} = runner_hello(state, [])

      assert {:push, frames, state} =
               runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "git", "service" => "git-upload-pack"})

      assert [%{"t" => "close", "ch" => 2, "error" => "A pass has no repository of Rail's."}] = runner_frames(frames)

      assert {:push, frames, state} = runner_message(state, %{"t" => "open", "ch" => 4, "kind" => "mac"})
      assert [%{"t" => "close", "ch" => 4, "error" => "A pass is lent no Mac."}] = runner_frames(frames)

      assert {:push, [{:text, signed}], _state} = runner_message(state, %{"t" => "sign", "id" => 1, "payload" => "eA=="})
      assert %{"t" => "signed", "id" => 1, "error" => "A pass commits nothing" <> _rest} = Jason.decode!(signed)
    end
  end

  describe "a file put into the sandbox" do
    test "crosses on a put channel of its own, 20 MB within the window as well as a few bytes", %{state: state} do
      state = runner_ready(state, [])
      big = :crypto.strong_rand_bytes(20 * 1_048_576)
      big_sha = :sha256 |> :crypto.hash(big) |> Base.encode16(case: :lower)
      small_sha = :sha256 |> :crypto.hash("export {}") |> Base.encode16(case: :lower)
      files = [%{path: "/w/big.bin", data: big, mode: 0o600}, %{path: "/w/driver.mjs", data: "export {}"}]
      ref = make_ref()

      assert {:push, frames, state} = RunnerSocket.handle_info({:transfer, self(), ref, {:put_files, files}}, state)

      assert [
               %{
                 "t" => "put",
                 "ch" => 1,
                 "path" => "/w/big.bin",
                 "mode" => 0o600,
                 "size" => 20_971_520,
                 "sha256" => ^big_sha
               },
               %{
                 "t" => "put",
                 "ch" => 3,
                 "path" => "/w/driver.mjs",
                 "mode" => 0o644,
                 "size" => 9,
                 "sha256" => ^small_sha
               },
               %{"t" => "eof", "ch" => 3, "stream" => 0}
             ] = runner_frames(frames)

      assert [{:binary, <<3::32, 0::8, 0::64, "export {}">>}] =
               for({:binary, <<3::32, _rest::binary>>} = f <- frames, do: f)

      take = fn frames, received ->
        for {:binary, <<1::32, 0::8, offset::64, payload::binary>>} <- frames, reduce: received do
          received when offset == byte_size(received) -> received <> payload
        end
      end

      received = take.(frames, "")
      assert byte_size(received) == 1_048_576

      {received, state} =
        Enum.reduce_while(Stream.cycle([:ack]), {received, state}, fn :ack, {received, state} ->
          ack = %{"t" => "ack", "ch" => 1, "stream" => 0, "offset" => byte_size(received)}
          assert {:push, more, state} = runner_message(state, ack)
          received = take.(more, received)

          case runner_frames(more) do
            [] -> {:cont, {received, state}}
            [%{"t" => "eof", "ch" => 1, "stream" => 0}] -> {:halt, {received, state}}
          end
        end)

      assert received == big

      assert {:push, [], state} =
               runner_message(state, %{"t" => "ack", "ch" => 1, "stream" => 0, "offset" => byte_size(big)})

      assert {:ok, state} = runner_message(state, %{"t" => "close", "ch" => 3})
      refute_received {^ref, _result}

      none = %{}

      assert {:push, [], %RunnerSocket{chans: ^none, transfers: ^none}} =
               runner_message(state, %{"t" => "close", "ch" => 1})

      assert_received {^ref, :ok}
    end

    test "the runner refusing a file fails the put, naming the first it refused", %{state: state} do
      state = runner_ready(state, [])
      files = [%{path: "/etc/a", data: "a"}, %{path: "/etc/b", data: "b"}]
      ref = make_ref()
      {:push, _frames, state} = RunnerSocket.handle_info({:transfer, self(), ref, {:put_files, files}}, state)

      assert {:ok, state} = runner_message(state, %{"t" => "close", "ch" => 1, "error" => "/etc/a: permission denied"})

      assert {:push, [], _state} =
               runner_message(state, %{"t" => "close", "ch" => 3, "error" => "/etc/b: permission denied"})

      assert_received {^ref, {:error, "/etc/a: permission denied"}}
    end

    test "nothing to put is in place at once, and nothing goes to a runner not yet ready", %{state: state} do
      ref = make_ref()

      assert {:ok, ^state} =
               RunnerSocket.handle_info({:transfer, self(), ref, {:put_files, [%{path: "/a", data: ""}]}}, state)

      assert_received {^ref, {:error, :not_running}}

      state = runner_ready(state, [])
      assert {:push, [], ^state} = RunnerSocket.handle_info({:transfer, self(), ref, {:put_files, []}}, state)
      assert_received {^ref, :ok}

      gone = %{state | chans: %{9 => %{put: make_ref(), queue: "", sent: 0, acked: 0, exit: :sent}}}
      none = %{}
      assert {:ok, %RunnerSocket{chans: ^none}} = runner_message(gone, %{"t" => "close", "ch" => 9})
    end

    test "a command's files and stdin are put before its exec, which reads its stdin from where it was put", %{
      state: state
    } do
      state = runner_ready(state, [])

      exec = %{
        "argv" => ["claude"],
        "env" => %{},
        "cwd" => "/w",
        "files" => [%{"path" => "/w/.rail/prompt.md", "data" => Base.encode64("Build it."), "mode" => 0o644}],
        "stdin" => Base.encode64("hello"),
        "stderr" => "separate"
      }

      assert {:push, frames, state} = RunnerSocket.handle_info({:follow, self(), "proc_files", 0, 0, exec}, state)

      assert [
               %{"t" => "put", "ch" => 3, "path" => "/w/.rail/prompt.md", "mode" => 0o644, "size" => 9},
               %{"t" => "eof", "ch" => 3},
               %{"t" => "put", "ch" => 5, "path" => "/tmp/rail-stdin-proc_files", "mode" => 0o600, "size" => 5},
               %{"t" => "eof", "ch" => 5}
             ] = runner_frames(frames)

      assert [{:binary, <<3::32, 0::8, 0::64, "Build it.">>}, {:binary, <<5::32, 0::8, 0::64, "hello">>}] =
               for({:binary, _bytes} = frame <- frames, do: frame)

      assert {:ok, state} = runner_message(state, %{"t" => "close", "ch" => 3})
      assert {:push, frames, _state} = runner_message(state, %{"t" => "close", "ch" => 5})

      assert [%{"t" => "exec", "id" => "proc_files", "ch" => 1, "stdin_path" => "/tmp/rail-stdin-proc_files"} = sent] =
               runner_frames(frames)

      refute Map.has_key?(sent, "files") or Map.has_key?(sent, "stdin")
    end

    test "a file its exec carries as bytes is put as they are", %{state: state} do
      state = runner_ready(state, [])

      exec = %{
        "argv" => ["true"],
        "files" => [%{"path" => "/s/design-kit/tailwind.js", "bytes" => "tw", "mode" => 0o644}]
      }

      assert {:push, frames, _state} = RunnerSocket.handle_info({:follow, self(), "proc_kit", 0, 0, exec}, state)

      assert [%{"t" => "put", "path" => "/s/design-kit/tailwind.js", "mode" => 0o644, "size" => 2}, %{"t" => "eof"}] =
               runner_frames(frames)

      assert [{:binary, <<_ch::32, 0::8, 0::64, "tw">>}] = for({:binary, _bytes} = frame <- frames, do: frame)
    end

    test "a command whose files could not be put fails, and one whose Follower went first is not started", %{
      state: state
    } do
      state = runner_ready(state, [])
      exec = %{"argv" => ["true"], "files" => [%{"path" => "/w/a", "data" => Base.encode64("a"), "mode" => 0o644}]}

      {:push, _frames, state} = RunnerSocket.handle_info({:follow, self(), "proc_refused", 0, 0, exec}, state)

      none = %{}

      assert {:push, [], %RunnerSocket{procs: ^none} = state} =
               runner_message(state, %{"t" => "close", "ch" => 3, "error" => "disk full"})

      assert_received {:runner_failed, "proc_refused", "Could not put the command's files in its sandbox: disk full"}

      follower = spawn(fn -> :ok end)
      {:push, _frames, state} = RunnerSocket.handle_info({:follow, follower, "proc_orphan", 0, 0, exec}, state)
      {:ok, state} = RunnerSocket.handle_info({:DOWN, make_ref(), :process, follower, :normal}, state)
      assert {:push, [], _state} = runner_message(state, %{"t" => "close", "ch" => 7})
    end
  end

  describe "a file brought out of the sandbox" do
    setup do
      dir = Path.join(System.tmp_dir!(), "runner_get_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      %{dir: dir}
    end

    test "crosses on a get channel, 20 MB of it, and is in place once its size and SHA-256 match", %{
      dir: dir,
      state: state
    } do
      state = runner_ready(state, [])
      big = :crypto.strong_rand_bytes(20 * 1_048_576)
      dest = Path.join([dir, "made", "big.bin"])
      ref = make_ref()

      assert {:push, [{:text, get}], state} =
               RunnerSocket.handle_info({:transfer, self(), ref, {:get_file, "/w/big.bin", dest}}, state)

      assert %{"t" => "get", "ch" => 1, "path" => "/w/big.bin"} = Jason.decode!(get)

      state =
        for offset <- 0..(byte_size(big) - 1)//65_536, reduce: state do
          state ->
            frame = <<1::32, 0::8, offset::64, binary_part(big, offset, 65_536)::binary>>
            assert {:push, [{:text, ack}], state} = RunnerSocket.handle_in({frame, opcode: :binary}, state)
            acked = offset + 65_536
            assert %{"t" => "ack", "ch" => 1, "offset" => ^acked} = Jason.decode!(ack)
            state
        end

      assert {:push, [_ack], state} = RunnerSocket.handle_in({<<1::32, 0::8, 0::64, "x">>, opcode: :binary}, state)
      refute File.exists?(dest)

      eof = %{
        "t" => "eof",
        "ch" => 1,
        "stream" => 0,
        "size" => byte_size(big),
        "sha256" => :sha256 |> :crypto.hash(big) |> Base.encode16(case: :lower)
      }

      none = %{}
      assert {:push, frames, %RunnerSocket{chans: ^none}} = runner_message(state, eof)
      assert [%{"t" => "close", "ch" => 1}] = runner_frames(frames)
      assert_received {^ref, :ok}
      assert File.read!(dest) == big
      assert File.ls!(Path.dirname(dest)) == ["big.bin"]
    end

    test "one whose size or SHA-256 does not match what the runner said is not put in place", %{
      dir: dir,
      state: state
    } do
      state = runner_ready(state, [])
      dest = Path.join(dir, "short.txt")

      for {eof, error} <- [
            {%{"size" => 4, "sha256" => "x"}, "#{dest}: got 3 bytes of 4"},
            {%{"size" => 3, "sha256" => "x"}, "#{dest}: its SHA-256 did not match what the runner sent"}
          ] do
        ref = make_ref()
        {:push, _get, state} = RunnerSocket.handle_info({:transfer, self(), ref, {:get_file, "/w/a", dest}}, state)
        ch = state.next_ch - 2
        {:push, _ack, state} = RunnerSocket.handle_in({<<ch::32, 0::8, 0::64, "abc">>, opcode: :binary}, state)
        assert {:push, _close, _state} = runner_message(state, Map.merge(eof, %{"t" => "eof", "ch" => ch, "stream" => 0}))
        assert_received {^ref, {:error, ^error}}
      end

      assert File.ls!(dir) == []
    end

    test "one that is missing, or that the runner closes before its end, is an error and leaves nothing", %{
      dir: dir,
      state: state
    } do
      state = runner_ready(state, [])
      dest = Path.join(dir, "gone.txt")

      for {close, error} <- [
            {%{"error" => "missing", "code" => 404}, :missing},
            {%{"error" => "/w/a: permission denied"}, "/w/a: permission denied"},
            {%{}, "the runner closed the file before its end"}
          ] do
        ref = make_ref()
        {:push, _get, state} = RunnerSocket.handle_info({:transfer, self(), ref, {:get_file, "/w/a", dest}}, state)
        ch = state.next_ch - 2
        assert {:ok, _state} = runner_message(state, Map.merge(close, %{"t" => "close", "ch" => ch}))
        assert_received {^ref, {:error, ^error}}
      end

      assert File.ls!(dir) == []
    end

    test "one with nowhere to go on Rail's disk is refused before it is asked for", %{dir: dir, state: state} do
      state = runner_ready(state, [])
      ref = make_ref()
      File.write!(Path.join(dir, "file"), "")

      assert {:ok, ^state} =
               RunnerSocket.handle_info(
                 {:transfer, self(), ref, {:get_file, "/w/a", Path.join([dir, "file", "a", "b"])}},
                 state
               )

      assert_received {^ref, {:error, error}}
      assert error == "#{dir}/file/a: not a directory"

      taken = Path.join(dir, "taken")
      File.mkdir_p!(Path.join(taken, "inside"))
      {:push, _get, state} = RunnerSocket.handle_info({:transfer, self(), ref, {:get_file, "/w/a", taken}}, state)

      eof = %{
        "t" => "eof",
        "ch" => 1,
        "stream" => 0,
        "size" => 0,
        "sha256" => Base.encode16(:crypto.hash(:sha256, ""), case: :lower)
      }

      assert {:push, _close, _state} = runner_message(state, eof)
      assert_received {^ref, {:error, error}}
      assert String.starts_with?(error, "#{taken}: ")
    end

    test "nothing is asked of a runner not yet ready", %{state: state} do
      ref = make_ref()
      assert {:ok, ^state} = RunnerSocket.handle_info({:transfer, self(), ref, {:get_file, "/w/a", "/tmp/a"}}, state)
      assert_received {^ref, {:error, :not_running}}
    end
  end

  test "a transfer is waited on until the connection answers, and not past its timeout or the connection's end", %{
    sandbox: sandbox
  } do
    assert {:error, :not_running} = RunnerSocket.put_files(sandbox.id, [])
    test_pid = self()

    conn =
      spawn(fn ->
        Registry.register(RunnerRegistry, sandbox.id, nil)
        send(test_pid, :registered)
        receive(do: ({:transfer, from, ref, {:put_files, []}} -> send(from, {ref, :ok})))
        receive(do: ({:transfer, _from, _ref, {:get_file, "/slow", _dest}} -> receive(do: (:never -> :ok))))
      end)

    assert_receive :registered
    assert :ok = RunnerSocket.put_files(sandbox.id, [])
    assert {:error, :timeout} = RunnerSocket.get_file(sandbox.id, "/slow", "/tmp/slow", 10)
    Process.exit(conn, :kill)

    spawn(fn ->
      Registry.register(RunnerRegistry, sandbox.id, nil)
      send(test_pid, :registered)
      receive(do: ({:transfer, _from, _ref, _request} -> exit(:boom)))
    end)

    assert_receive :registered
    assert {:error, :not_running} = RunnerSocket.get_file(sandbox.id, "/w/a", "/tmp/a")
  end

  describe "a mac channel" do
    setup %{live: live, project: project} do
      {host, _token} = mac_host(%{"name" => "mac-#{project.key}"})
      test_pid = self()

      host_conn =
        spawn_link(fn ->
          {:ok, _owner} = Registry.register(HostRegistry, host.id, nil)
          send(test_pid, :host_up)

          fn ->
            receive do
              {:call, from, ref, "create", _params} ->
                send(from, {ref, {:ok, %{"user" => "rail-mac"}}})

              {:open_tcp, from, ref, sandbox, owner_ch} ->
                send(test_pid, {:opened, sandbox, owner_ch})
                send(from, {ref, {:ok, self(), 7}})

              other ->
                send(test_pid, {:host_got, other})
            end
          end
          |> Stream.repeatedly()
          |> Stream.run()
        end)

      assert_receive :host_up
      %{host_conn: host_conn, os_process: Repo.update!(OsProcess.changeset(live, %{platform: :ios}))}
    end

    test "is refused while the task holds no grant, and once its grant is released", %{
      os_process: os_process,
      state: state
    } do
      state = runner_ready(state, [])
      assert {:push, frames, state} = runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "mac"})

      assert [%{"t" => "close", "ch" => 2, "error" => "No Mac is lent to this task now: call mac_connect first."}] =
               runner_frames(frames)

      assert {:ok, _grant, _files} = Tools.grant_mac(os_process)
      :ok = Tools.release_mac(os_process)
      assert_receive {:host_got, {:tell, "stop", _params}}

      assert {:push, frames, _state} = runner_message(state, %{"t" => "open", "ch" => 4, "kind" => "mac"})
      assert [%{"t" => "close", "ch" => 4, "error" => "No Mac is lent" <> _rest}] = runner_frames(frames)
    end

    test "is refused while the Mac lent to the task is not connected", %{
      host_conn: host_conn,
      os_process: os_process,
      state: state
    } do
      assert {:ok, _grant, _files} = Tools.grant_mac(os_process)
      Process.unlink(host_conn)
      ref = Process.monitor(host_conn)
      Process.exit(host_conn, :kill)
      assert_receive {:DOWN, ^ref, :process, ^host_conn, :killed}

      state = runner_ready(state, [])
      assert {:push, frames, _state} = runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "mac"})
      assert [%{"t" => "close", "ch" => 2, "error" => "The Mac is not connected to Rail."}] = runner_frames(frames)
    end

    test "is bridged to a tcp channel to the Mac's sshd, both ways, to its eof and close on either side", %{
      os_process: os_process,
      state: state,
      task: %Task{id: task_id}
    } do
      assert {:ok, _grant, _files} = Tools.grant_mac(os_process)
      state = runner_ready(state, [])

      assert {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 2, "kind" => "mac"})
      assert_received {:opened, ^task_id, 2}

      assert {:push, [{:text, ack}], state} =
               RunnerSocket.handle_in({<<2::32, 0::8, 0::64, "SSH-2.0-OpenSSH">>, opcode: :binary}, state)

      assert %{"t" => "ack", "ch" => 2, "offset" => 15} = Jason.decode!(ack)
      assert_receive {:host_got, {:tcp_send, 7, "SSH-2.0-OpenSSH"}}

      assert {:push, [{:binary, <<2::32, 0::8, 0::64, "SSH-2.0-sshd">>}], state} =
               RunnerSocket.handle_info({:mac_data, 2, "SSH-2.0-sshd"}, state)

      assert {:ok, state} = runner_message(state, %{"t" => "eof", "ch" => 2, "stream" => 0})
      assert_receive {:host_got, {:tcp_eof, 7}}

      assert {:push, frames, state} = RunnerSocket.handle_info({:mac_eof, 2}, state)
      assert [%{"t" => "eof", "ch" => 2, "stream" => 0}] = runner_frames(frames)

      assert {:push, frames, state} = RunnerSocket.handle_info({:mac_closed, 2, "sshd went away"}, state)
      assert [%{"t" => "close", "ch" => 2, "error" => "sshd went away"}] = runner_frames(frames)

      for message <- [{:mac_data, 2, "late"}, {:mac_eof, 2}, {:mac_closed, 2, nil}],
          do: assert({:ok, ^state} = RunnerSocket.handle_info(message, state))

      {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 4, "kind" => "mac"})
      assert {:push, frames, state} = RunnerSocket.handle_info({:mac_closed, 4, nil}, state)
      assert [%{"t" => "close", "ch" => 4} = close] = runner_frames(frames)
      refute Map.has_key?(close, "error")

      {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 6, "kind" => "mac"})
      assert {:ok, state} = runner_message(state, %{"t" => "close", "ch" => 6})
      assert_receive {:host_got, {:tcp_close, 7}}

      {:ok, state} = runner_message(state, %{"t" => "open", "ch" => 8, "kind" => "mac"})
      assert :ok = RunnerSocket.terminate(:closed, state)
      assert_receive {:host_got, {:tcp_close, 7}}
    end
  end
end
