defmodule Rail.Tools.BootTest do
  # Serial, as FollowerTest is: Boot lends a Follower the database after it starts, and a restarted one not at all.
  use Rail.DataCase, async: false
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Boot
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.FollowerRegistry
  alias Rail.Tools.FollowerSupervisor
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.ToolchainInstall
  alias Rail.Tools.Workers.InstallToolchain

  # Boot adopts real OS processes, so these run real children.
  @moduletag :real_spawn

  setup do
    tmp_dir = Path.join(System.tmp_dir!(), "boot_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)

    on_exit(fn -> File.rm_rf(tmp_dir) end)

    # Adoption hands the row to a Follower, which reads the stream format off the
    # run's role, so every run here needs a real role behind it.

    project =
      %Project{}
      |> Project.changeset(%{
        name: "Boot Project",
        github_repo: "org/boot-#{System.unique_integer([:positive])}",
        github_installation_id: System.unique_integer([:positive]),
        key: "BOO",
        default_branch: "main",
        clone_path: Path.join(tmp_dir, "clone")
      })
      |> Repo.insert!()

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        cli: :claude,
        stage: :engineer,
        name: "boot role",
        model: "claude-opus-5-5",
        system_prompt: "You are the engineer."
      })

    %{tmp_dir: tmp_dir, project: project, role: role}
  end

  test "adopts live child process, starts Follower and replays stream", %{tmp_dir: tmp_dir, role: role} do
    run =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    stream_path = Path.join(tmp_dir, "live_adopt.ndjson")
    line1 = ~s({"type":"system","session_id":"sess-live-adopt"})
    File.write!(stream_path, "#{line1}\n")
    File.write!("#{stream_path}.err", "")

    port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["10"]])
    {:os_pid, pid} = Port.info(port, :os_pid)

    %OsProcess{id: os_process_id} =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: stream_path,
        status: :running,
        os_pid: pid,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    results = Boot.reconcile()
    assert [{:adopted_live, %OsProcess{id: ^os_process_id}, follower_pid}] = results
    assert is_pid(follower_pid)
    assert Process.alive?(follower_pid)

    # Calling adopt again sees it is already followed
    repeat = Boot.reconcile()
    assert [{:already_following, _run, ^follower_pid}] = repeat

    FollowerSupervisor.stop_follower(follower_pid)
    Tools.terminate_os_process(pid, grace_period: 50)
  end

  test "a live process adopted again resumes past what its last Follower logged", %{tmp_dir: tmp_dir, role: role} do
    run =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run.id}")

    stream_path = Path.join(tmp_dir, "resume_live.ndjson")
    line1 = ~s({"type":"system","subtype":"init","session_id":"sess-resume-live"})
    line2 = ~s({"type":"assistant","message":{"content":[{"type":"text","text":"not logged yet"}]}})
    File.write!(stream_path, "#{line1}\n#{line2}\n")
    File.write!("#{stream_path}.err", "")

    port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["10"]])
    {:os_pid, pid} = Port.info(port, :os_pid)

    %OsProcess{}
    |> OsProcess.changeset(%{
      run_id: run.id,
      task_id: run.task_id,
      stream_path: stream_path,
      status: :running,
      os_pid: pid,
      stream_offset: byte_size(line1) + 1,
      started_at: DateTime.utc_now()
    })
    |> Repo.insert!()

    assert [{:adopted_live, %OsProcess{}, follower_pid}] = Boot.reconcile()

    assert_receive {:run_events, _run_id, [%{line: ^line2}]}, 5_000
    assert [^line2] = Enum.map(Pipeline.list_run_events(run), & &1.line)

    FollowerSupervisor.stop_follower(follower_pid)
    Tools.terminate_os_process(pid, grace_period: 50)
  end

  test "a dead process has the lines nobody logged written before it settles", %{tmp_dir: tmp_dir, role: role} do
    run =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    stream_path = Path.join(tmp_dir, "resume_dead.ndjson")
    line1 = ~s({"type":"system","subtype":"init","session_id":"sess-resume-dead"})
    line2 = ~s({"type":"result","subtype":"success","session_id":"sess-resume-dead","usage":{"input_tokens":1}})
    File.write!(stream_path, "#{line1}\n#{line2}\n")
    File.write!("#{stream_path}.err", "")

    %OsProcess{}
    |> OsProcess.changeset(%{
      run_id: run.id,
      task_id: run.task_id,
      stream_path: stream_path,
      status: :running,
      os_pid: 999_997,
      stream_offset: byte_size(line1) + 1,
      started_at: DateTime.utc_now()
    })
    |> Repo.insert!()

    assert [{:adopted_dead, %OsProcess{}}] = Boot.reconcile()

    assert [^line2] = Enum.map(Pipeline.list_run_events(run), & &1.line)
    assert {:ok, %Run{status: :finished, conversation_id: "sess-resume-dead"}} = Pipeline.get_run(run.id)
  end

  test "settles dead child process as finished while unwatched", %{tmp_dir: tmp_dir, role: role} do
    run =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    stream_path = Path.join(tmp_dir, "dead_adopt.ndjson")

    line1 =
      ~s({"type":"result","subtype":"success","session_id":"sess-dead-1","usage":{"input_tokens":150,"output_tokens":75}})

    File.write!(stream_path, "#{line1}\n")
    File.write!("#{stream_path}.err", "")

    dead_pid = 999_998

    _run =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: stream_path,
        status: :running,
        os_pid: dead_pid,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    results = Boot.reconcile()
    assert [{:adopted_dead, %OsProcess{status: :adopted_dead}}] = results

    # Run should be settled
    {:ok, settled_run} = Pipeline.get_run(run.id)
    assert settled_run.status == :finished
    assert settled_run.exit_code == 0
    assert settled_run.conversation_id == "sess-dead-1"
    assert settled_run.usage.input_tokens == 150
  end

  test "settles dead child process with no result as failure with transient pattern", %{
    tmp_dir: tmp_dir,
    role: role
  } do
    run =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    stream_path = Path.join(tmp_dir, "no_result.ndjson")
    File.write!(stream_path, ~s({"type":"system","session_id":"sess-incomplete"}\n))
    File.write!("#{stream_path}.err", "")

    _run =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: stream_path,
        status: :running,
        os_pid: 999_997,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    results = Boot.reconcile()
    assert [{:adopted_dead, %OsProcess{status: :adopted_dead}}] = results

    {:ok, settled_run} = Pipeline.get_run(run.id)
    assert settled_run.status == :finished
    assert settled_run.exit_code == -1
    assert settled_run.error =~ "without reporting a result"
  end

  test "starting run without PID times out and fails after 60s", %{tmp_dir: tmp_dir, role: role} do
    run =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :starting,
        started_at: DateTime.shift(DateTime.utc_now(), second: -70)
      })
      |> Repo.insert!()

    stream_path = Path.join(tmp_dir, "stalled_starting.ndjson")
    File.write!(stream_path, "")
    File.write!("#{stream_path}.err", "")

    _run =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: stream_path,
        status: :starting,
        os_pid: nil,
        started_at: DateTime.shift(DateTime.utc_now(), second: -70)
      })
      |> Repo.insert!()

    results = Boot.reconcile(timeout_seconds: 60)
    assert [{:failed_starting, %OsProcess{status: :finished}}] = results

    {:ok, settled_run} = Pipeline.get_run(run.id)
    assert settled_run.status == :finished
    assert settled_run.error =~ "Spawn timed out"
  end

  test "starting run within timeout is left alone", %{tmp_dir: tmp_dir, role: role} do
    run =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :starting,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    stream_path = Path.join(tmp_dir, "fresh_starting.ndjson")
    File.write!(stream_path, "")
    File.write!("#{stream_path}.err", "")

    %OsProcess{id: os_process_id} =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: stream_path,
        status: :starting,
        os_pid: nil,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    results = Boot.reconcile(timeout_seconds: 60)
    assert [{:still_starting, %OsProcess{id: ^os_process_id}}] = results
  end

  test "ignores a process that has already finished", %{tmp_dir: tmp_dir, role: role} do
    run =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    stream_path = Path.join(tmp_dir, "finished.ndjson")
    File.write!(stream_path, "")
    File.write!("#{stream_path}.err", "")

    Repo.insert!(%OsProcess{
      run_id: run.id,
      task_id: run.task_id,
      stream_path: stream_path,
      status: :finished,
      os_pid: 999_991,
      started_at: DateTime.utc_now()
    })

    assert Boot.reconcile() == []
  end

  test "a toolchain install the last BEAM left unsettled is queued again as Rail boots, and only then", %{
    project: project
  } do
    %ToolchainInstall{id: interrupted_id} =
      %ToolchainInstall{}
      |> ToolchainInstall.changeset(%{command: "mise install", head_sha: "abc123", status: :installing}, project.id)
      |> Repo.insert!()

    %ToolchainInstall{}
    |> ToolchainInstall.changeset(%{command: "mise install", head_sha: "def456", status: :failed}, project.id)
    |> Repo.insert!()

    Boot.reconcile()
    assert [] = all_enqueued(worker: InstallToolchain)

    Boot.reconcile(boot: true)
    assert [%Oban.Job{args: %{"install_id" => ^interrupted_id}}] = all_enqueued(worker: InstallToolchain)
  end

  test "start_link/1 stays out of the tree while adoption on boot is off" do
    assert Boot.start_link([]) == :ignore
  end

  test "start_link/1 reconciles as a task when adoption on boot is enabled" do
    stub(Rail, :adopt_on_boot?, fn -> true end)

    {:ok, pid} = Boot.start_link([])
    assert is_pid(pid)

    # The task finishes and exits normally, when the scheduler gets to it.
    eventually(fn -> refute Process.alive?(pid) end)
  end

  test "settles dead run with various error and stderr combinations", %{tmp_dir: tmp_dir, role: role} do
    # Case 1: both result_error and stderr
    run1 =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    stream1 = Path.join(tmp_dir, "err1.ndjson")
    File.write!(stream1, ~s({"type":"result","subtype":"error","is_error":true}\n))
    File.write!("#{stream1}.err", "stderr log output\n\n")

    Repo.insert!(%OsProcess{
      run_id: run1.id,
      task_id: run1.task_id,
      stream_path: stream1,
      status: :running,
      os_pid: 999_980,
      started_at: DateTime.utc_now()
    })

    Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run1.id}")

    Boot.reconcile()

    assert_receive {:os_process_finished, _run, outcome1}, 500
    assert outcome1.error =~ "claude reported error"
    assert outcome1.error =~ "stderr log output"

    # Case 2: result_error only (no stderr)
    run2 =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    stream2 = Path.join(tmp_dir, "err2.ndjson")
    File.write!(stream2, ~s({"type":"result","subtype":"error_max_turns","is_error":true}\n))
    File.write!("#{stream2}.err", "")

    Repo.insert!(%OsProcess{
      run_id: run2.id,
      task_id: run2.task_id,
      stream_path: stream2,
      status: :running,
      os_pid: 999_981,
      started_at: DateTime.utc_now()
    })

    Boot.reconcile()
    {:ok, r2} = Pipeline.get_run(run2.id)
    assert r2.error == "claude reported error_max_turns"

    # Case 3: stderr only, saw_result was true
    run3 =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    stream3 = Path.join(tmp_dir, "err3.ndjson")
    File.write!(stream3, ~s({"type":"result","subtype":"success"}\n))
    File.write!("#{stream3}.err", "only stderr output\n")

    Repo.insert!(%OsProcess{
      run_id: run3.id,
      task_id: run3.task_id,
      stream_path: stream3,
      status: :running,
      os_pid: 999_982,
      started_at: DateTime.utc_now()
    })

    Boot.reconcile()
    {:ok, r3} = Pipeline.get_run(run3.id)
    assert r3.error == "only stderr output"

    # Case 4: stream path does not exist
    run4 =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    %OsProcess{id: run4_id} =
      Repo.insert!(%OsProcess{
        run_id: run4.id,
        task_id: run4.task_id,
        stream_path: Path.join(tmp_dir, "nonexistent.ndjson"),
        status: :running,
        os_pid: 999_983,
        started_at: DateTime.utc_now()
      })

    assert [{:adopted_dead, %OsProcess{id: ^run4_id}}] = Boot.reconcile()
  end

  test "settles a dead command from the status it wrote on its way out", %{tmp_dir: tmp_dir, role: role} do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })

    stream_path = Path.join(tmp_dir, "dead_command.log")
    File.write!(stream_path, "copied the database\n")
    File.write!("#{stream_path}.exit", "0\n")

    %OsProcess{}
    |> OsProcess.changeset(%{
      run_id: run.id,
      task_id: run.task_id,
      kind: :setup,
      stream_path: stream_path,
      status: :running,
      os_pid: 999_997,
      started_at: DateTime.utc_now()
    })
    |> Repo.insert!()

    assert [{:adopted_dead, %OsProcess{exit_code: 0}}] = Boot.reconcile()
    assert {:ok, %Run{status: :finished, exit_code: 0, error: nil}} = Pipeline.get_run(run.id)
    assert [%{line: "copied the database"}] = Pipeline.list_run_events(run)
  end

  test "a dead command that never wrote how it exited is a failure", %{tmp_dir: tmp_dir, role: role} do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })

    stream_path = Path.join(tmp_dir, "killed_command.log")
    File.write!(stream_path, "")

    %OsProcess{}
    |> OsProcess.changeset(%{
      run_id: run.id,
      task_id: run.task_id,
      kind: :setup,
      stream_path: stream_path,
      status: :running,
      os_pid: 999_996,
      started_at: DateTime.utc_now()
    })
    |> Repo.insert!()

    assert [{:adopted_dead, %OsProcess{exit_code: -1}}] = Boot.reconcile()

    assert {:ok, %Run{exit_code: -1, error: "Ended while Rail was not watching it, without recording how it exited."}} =
             Pipeline.get_run(run.id)
  end

  test "a dead command that failed keeps the status it failed with", %{tmp_dir: tmp_dir, role: role} do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })

    stream_path = Path.join(tmp_dir, "failed_command.log")
    File.write!(stream_path, "")
    File.write!("#{stream_path}.exit", "2\n")

    %OsProcess{}
    |> OsProcess.changeset(%{
      run_id: run.id,
      task_id: run.task_id,
      kind: :setup,
      stream_path: stream_path,
      status: :running,
      os_pid: 999_995,
      started_at: DateTime.utc_now()
    })
    |> Repo.insert!()

    assert [{:adopted_dead, %OsProcess{exit_code: 2}}] = Boot.reconcile()
    assert {:ok, %Run{exit_code: 2, error: "Exited with code 2"}} = Pipeline.get_run(run.id)
  end

  describe "a Docker sandbox that outlived Rail" do
    # A run that settles needs a real task behind it.
    setup %{project: project, role: role, tmp_dir: tmp_dir} do
      issue =
        %Issue{}
        |> Issue.changeset(%{
          project_id: project.id,
          identifier: "BOO-#{System.unique_integer([:positive])}",
          title: "Boot Issue",
          state: :todo
        })
        |> Repo.insert!()

      task =
        %Task{}
        |> Task.changeset(
          %{
            issue_id: issue.id,
            stage: :engineer,
            worktree_name: "boot-#{System.unique_integer([:positive])}",
            worktree_path: Path.join(tmp_dir, "worktree"),
            scratch_path: Path.join(tmp_dir, "scratch")
          },
          project.id
        )
        |> Repo.insert!()

      {:ok, run} =
        Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

      %{run: run}
    end

    test "is adopted, and what it wrote while Rail was away is logged after what came before", %{
      run: run,
      tmp_dir: tmp_dir
    } do
      {:ok, state} = Agent.start_link(fn -> %{"Running" => true} end)

      Req.Test.stub(Docker, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/containers/c-live/json"} -> Req.Test.json(conn, %{"State" => Agent.get(state, & &1)})
          {"DELETE", "/containers/c-live"} -> Plug.Conn.send_resp(conn, 204, "")
        end
      end)

      stream_path = Path.join(tmp_dir, "live_docker.ndjson")
      before = ~s({"type":"system","subtype":"init","session_id":"sess-docker"})
      during = ~s({"type":"assistant","message":{"content":[{"type":"text","text":"written while Rail was away"}]}})
      File.write!(stream_path, "#{before}\n#{during}\n")
      File.write!("#{stream_path}.err", "")

      os_process =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: run.task_id,
          stream_path: stream_path,
          status: :running,
          runtime: :docker,
          container_id: "c-live",
          stream_offset: byte_size(before) + 1,
          started_at: DateTime.utc_now(),
          reserved_cpus: 1
        })

      Pipeline.append_run_events(run.id, os_process.id, [before])
      Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run.id}")

      # Lazily, so the Follower adoption starts has it from its first tick, and again if it restarts.
      Req.Test.allow(Docker, self(), fn -> GenServer.whereis({:via, Registry, {FollowerRegistry, os_process.id}}) end)

      assert [{:adopted_live, %OsProcess{}, _follower_pid}] = Boot.reconcile()

      eventually(fn ->
        assert [^before, ^during] = Enum.map(Pipeline.list_run_events(run), & &1.line)
      end)

      result = ~s({"type":"result","subtype":"success","session_id":"sess-docker","usage":{"input_tokens":7}})
      File.write!(stream_path, "#{result}\n", [:append])
      Agent.update(state, fn _running -> %{"Running" => false, "ExitCode" => 0, "OOMKilled" => false} end)

      assert_receive {:os_process_finished, %OsProcess{exit_code: 0}, %{error: nil}}, 5_000
      assert {:ok, %Run{status: :finished, exit_code: 0, usage: %Run.Usage{input_tokens: 7}}} = Pipeline.get_run(run.id)
    end

    test "that exited while Rail was away settles from how its container exited, and the whole stream", %{
      run: run,
      tmp_dir: tmp_dir
    } do
      Req.Test.stub(Docker, fn conn ->
        Req.Test.json(conn, %{"State" => %{"Running" => false, "ExitCode" => 0, "OOMKilled" => false}})
      end)

      stream_path = Path.join(tmp_dir, "exited_docker.ndjson")
      File.write!(stream_path, ~s({"type":"system","session_id":"sess-exited"}\n))
      File.write!("#{stream_path}.err", "")

      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: stream_path,
        status: :running,
        runtime: :docker,
        container_id: "c-exited",
        started_at: DateTime.utc_now()
      })

      Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run.id}")

      assert [{:adopted_dead, %OsProcess{exit_code: 0, ended_reason: :finished}}] = Boot.reconcile()
      assert_received {:os_process_finished, %OsProcess{}, %{exit_code: 0, error: nil}}

      assert [~s({"type":"system","session_id":"sess-exited"})] = Enum.map(Pipeline.list_run_events(run), & &1.line)
    end

    test "that ran out of memory while Rail was away says so", %{run: run, tmp_dir: tmp_dir} do
      Req.Test.stub(Docker, fn conn ->
        Req.Test.json(conn, %{"State" => %{"Running" => false, "ExitCode" => 137, "OOMKilled" => true}})
      end)

      stream_path = Path.join(tmp_dir, "oom_docker.ndjson")
      File.write!(stream_path, "")
      File.write!("#{stream_path}.err", "")

      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: stream_path,
        status: :running,
        runtime: :docker,
        container_id: "c-oom",
        started_at: DateTime.utc_now(),
        reserved_cpus: 2
      })

      assert [{:adopted_dead, %OsProcess{exit_code: 137, ended_reason: :out_of_memory}}] = Boot.reconcile()
      assert {:ok, %Run{error: "Killed: this machine ran out of memory."}} = Pipeline.get_run(run.id)
    end

    test "running CI has its exit file as its result", %{run: run, tmp_dir: tmp_dir} do
      Req.Test.stub(Docker, fn conn ->
        Req.Test.json(conn, %{"State" => %{"Running" => false, "ExitCode" => 3, "OOMKilled" => false}})
      end)

      stream_path = Path.join(tmp_dir, "ci_docker.log")
      File.write!(stream_path, "3 tests, 1 failure\n")
      File.write!("#{stream_path}.exit", "3\n")

      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: run.task_id,
        kind: :ci,
        stream_path: stream_path,
        status: :running,
        runtime: :docker,
        container_id: "c-ci",
        started_at: DateTime.utc_now()
      })

      assert [{:adopted_dead, %OsProcess{exit_code: 3}}] = Boot.reconcile()

      assert ["3 tests, 1 failure" | _settled] = Enum.map(Pipeline.list_run_events(run), & &1.line)
    end

    test "that exited while Rail was away says what went wrong, as its Follower would have", %{
      role: role,
      tmp_dir: tmp_dir
    } do
      Req.Test.stub(Docker, fn
        %{method: "DELETE"} = conn ->
          Plug.Conn.send_resp(conn, 204, "")

        %{request_path: "/containers/" <> rest} = conn ->
          code = rest |> String.split("/") |> hd() |> String.replace_prefix("c-code-", "") |> String.to_integer()
          Req.Test.json(conn, %{"State" => %{"Running" => false, "ExitCode" => code, "OOMKilled" => false}})
      end)

      result_error = ~s({"type":"result","subtype":"error","is_error":true,"result":"It broke"})

      cases = [
        {1, result_error, "warn", "claude reported error: It broke\nwarn", :finished},
        {2, result_error, "", "claude reported error: It broke", :finished},
        {3, "", "only stderr", "only stderr", :finished},
        {137, "", "", "Exited with code 137", :killed}
      ]

      for {code, line, stderr, error, ended_reason} <- cases do
        {:ok, run} =
          Pipeline.create_run(%{
            task_id: UXID.generate!(prefix: "tsk"),
            role_id: role.id,
            status: :running,
            started_at: DateTime.utc_now()
          })

        stream_path = Path.join(tmp_dir, "code_#{code}.ndjson")
        File.write!(stream_path, if(line == "", do: "", else: "#{line}\n"))
        File.write!("#{stream_path}.err", stderr)

        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: run.task_id,
          stream_path: stream_path,
          status: :running,
          runtime: :docker,
          container_id: "c-code-#{code}",
          started_at: DateTime.utc_now()
        })

        assert [{:adopted_dead, %OsProcess{exit_code: ^code, ended_reason: ^ended_reason}}] = Boot.reconcile()
        assert {:ok, %Run{error: ^error}} = Pipeline.get_run(run.id)
      end
    end

    test "a container Docker no longer has is settled as ended, and one it cannot answer for keeps running", %{
      run: run,
      tmp_dir: tmp_dir
    } do
      Req.Test.stub(Docker, fn
        %{request_path: "/containers/c-removed/json"} = conn ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "No such container"})

        %{request_path: "/containers/c-silent/json"} = conn ->
          Req.Test.transport_error(conn, :timeout)

        %{method: "DELETE"} = conn ->
          Plug.Conn.send_resp(conn, 204, "")
      end)

      stream_path = Path.join(tmp_dir, "silent.ndjson")
      File.write!(stream_path, "")

      [_removed, silent] =
        for container_id <- ["c-removed", "c-silent"] do
          Repo.insert!(%OsProcess{
            run_id: run.id,
            task_id: run.task_id,
            stream_path: stream_path,
            status: :running,
            runtime: :docker,
            container_id: container_id,
            started_at: DateTime.utc_now()
          })
        end

      Req.Test.allow(Docker, self(), fn -> GenServer.whereis({:via, Registry, {FollowerRegistry, silent.id}}) end)

      assert [{:adopted_dead, %OsProcess{container_id: "c-removed"}}, {:adopted_live, %OsProcess{}, follower_pid}] =
               Enum.sort_by(Boot.reconcile(), &elem(&1, 0))

      FollowerSupervisor.stop_follower(follower_pid)
    end
  end

  describe "in Docker" do
    setup do
      stub(Rail, :sandbox_runtime, fn -> :docker end)
      :ok
    end

    # A settled row's container may still be running: a stop that never reached Docker, or
    # a launch Rail went down in the middle of. Removing it has to kill it too.
    test "force-removes the containers of sandboxes that have settled, and leaves the rest", %{role: role} do
      {:ok, run} =
        Pipeline.create_run(%{
          task_id: UXID.generate!(prefix: "tsk"),
          role_id: role.id,
          status: :running,
          started_at: DateTime.utc_now()
        })

      settled =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: run.task_id,
          stream_path: "/dev/null",
          status: :finished,
          started_at: DateTime.utc_now()
        })

      test_pid = self()

      live =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: run.task_id,
          stream_path: "/dev/null",
          status: :running,
          runtime: :docker,
          container_id: "c-live",
          started_at: DateTime.utc_now()
        })

      Req.Test.allow(Docker, self(), fn -> GenServer.whereis({:via, Registry, {FollowerRegistry, live.id}}) end)

      Req.Test.stub(Docker, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/info"} ->
            Req.Test.json(conn, %{"NCPU" => 4, "MemTotal" => 8 * 1024 ** 3})

          {"GET", "/containers/json"} ->
            Req.Test.json(conn, [
              %{"Id" => "c-settled", "State" => "running", "Labels" => %{"dev.railai.sandbox" => settled.id}},
              %{"Id" => "c-unknown", "State" => "exited", "Labels" => %{"dev.railai.sandbox" => "proc_nobody"}},
              %{"Id" => "c-live", "State" => "running", "Labels" => %{"dev.railai.sandbox" => live.id}},
              # A browser whose sandbox ended is in a namespace that went with it.
              %{"Id" => "c-orphan", "State" => "running", "Labels" => %{"dev.railai.sidecar" => "sbx_ended"}}
            ])

          {"GET", "/containers/c-live/json"} ->
            Req.Test.json(conn, %{"State" => %{"Running" => true}})

          {"DELETE", "/containers/" <> id} ->
            send(test_pid, {:removed, id, conn.query_string})
            Plug.Conn.send_resp(conn, 204, "")
        end
      end)

      assert [{:adopted_live, %OsProcess{}, follower_pid}] = Boot.reconcile()
      FollowerSupervisor.stop_follower(follower_pid)

      assert_received {:removed, "c-settled", "force=true"}
      assert_received {:removed, "c-unknown", "force=true"}
      assert_received {:removed, "c-orphan", "force=true"}
      refute_received {:removed, "c-live", _query}
    end

    # A pass Oban started as Rail came back is not the one the restart cut off.
    test "as Rail boots, removes the agent pass containers older than this BEAM, and keeps the rest" do
      test_pid = self()
      {up_ms, _since_last_call} = :erlang.statistics(:wall_clock)
      before_boot = System.os_time(:second) - div(up_ms, 1000) - 60

      Req.Test.stub(Docker, fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        case {conn.method, conn.request_path, conn.query_params} do
          {"GET", "/info", _params} ->
            Req.Test.json(conn, %{"NCPU" => 4, "MemTotal" => 8 * 1024 ** 3})

          {"GET", "/containers/json", %{"filters" => ~s({"label":["dev.railai.agent"]})}} ->
            Req.Test.json(conn, [
              %{"Id" => "c-cut-off", "Created" => before_boot, "Labels" => %{"dev.railai.agent" => "true"}},
              %{"Id" => "c-new", "Created" => System.os_time(:second), "Labels" => %{"dev.railai.agent" => "true"}}
            ])

          {"GET", "/containers/json", %{"filters" => ~s({"label":["dev.railai.sandbox"]})}} ->
            Req.Test.json(conn, [])

          {"GET", "/containers/json", %{"filters" => ~s({"label":["dev.railai.task-sandbox"]})}} ->
            Req.Test.json(conn, [])

          {"GET", "/containers/json", %{"filters" => ~s({"label":["dev.railai.sidecar"]})}} ->
            Req.Test.json(conn, [])

          {"DELETE", "/containers/" <> id, _params} ->
            send(test_pid, {:removed, id, conn.query_string})
            Plug.Conn.send_resp(conn, 204, "")
        end
      end)

      assert [] = Boot.reconcile()
      refute_received {:removed, _id, _query}

      assert [] = Boot.reconcile(boot: true)
      assert_received {:removed, "c-cut-off", "force=true"}
      refute_received {:removed, "c-new", _query}
    end

    test "brings tasks' sandboxes in line with their containers, and stops the ones left idle", %{
      project: project,
      role: role
    } do
      test_pid = self()
      stub(Rail.Git, :sync_checkout, fn _task -> :ok end)
      long_ago = DateTime.shift(DateTime.utc_now(), hour: -1)

      [busy, gone, idle, fresh] =
        for name <- ["busy", "gone", "idle", "fresh"] do
          issue =
            %Issue{}
            |> Issue.changeset(%{project_id: project.id, identifier: "BOO-#{name}", title: name, state: :todo})
            |> Repo.insert!()

          task =
            %Task{}
            |> Task.changeset(
              %{
                issue_id: issue.id,
                stage: :engineer,
                worktree_name: name,
                worktree_path: "/w/#{name}",
                scratch_path: "/s/#{name}"
              },
              project.id
            )
            |> Repo.insert!()

          started = if name == "fresh", do: DateTime.utc_now(), else: long_ago

          Repo.insert!(%Sandbox{
            task_id: task.id,
            engine: :docker,
            image: "rail-sandbox:latest",
            volume: "rail-#{name}",
            status: :running,
            container_id: "c-#{name}",
            started_at: started
          })
        end

      {:ok, run} = Pipeline.create_run(%{task_id: busy.task_id, role_id: role.id, status: :running, started_at: long_ago})

      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: busy.task_id,
        sandbox_id: busy.id,
        stream_path: "/dev/null",
        status: :finished,
        started_at: long_ago,
        ended_at: long_ago
      })

      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: busy.task_id,
        sandbox_id: busy.id,
        stream_path: "/dev/null",
        status: :running,
        started_at: long_ago
      })

      Req.Test.stub(Docker, fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        case {conn.method, conn.request_path, conn.query_params} do
          {"GET", "/info", _params} ->
            Req.Test.json(conn, %{"NCPU" => 4, "MemTotal" => 8 * 1024 ** 3})

          {"GET", "/containers/json", %{"filters" => ~s({"label":["dev.railai.task-sandbox"]})}} ->
            label = %{"dev.railai.task-sandbox" => "x"}

            Req.Test.json(conn, [
              %{"Id" => "c-busy", "State" => "running", "Labels" => label},
              %{"Id" => "c-gone", "State" => "exited", "Labels" => label},
              %{"Id" => "c-idle", "State" => "running", "Labels" => label},
              %{"Id" => "c-fresh", "State" => "running", "Labels" => label},
              %{"Id" => "c-stray", "State" => "running", "Labels" => label},
              %{"Id" => "c-other", "State" => "running", "Labels" => %{}}
            ])

          {"GET", "/containers/json", _params} ->
            Req.Test.json(conn, [])

          {"POST", "/containers/" <> stop, _params} ->
            send(test_pid, {:stopped, stop})
            Plug.Conn.send_resp(conn, 204, "")

          {"DELETE", "/containers/" <> id, _params} ->
            send(test_pid, {:removed, id})
            Plug.Conn.send_resp(conn, 204, "")
        end
      end)

      Boot.reconcile()

      assert_received {:removed, "c-stray"}
      refute_received {:removed, "c-other"}
      assert_received {:removed, "c-gone"}
      assert_received {:stopped, "c-idle/stop"}
      assert_received {:removed, "c-idle"}
      refute_received {:removed, "c-busy"}
      refute_received {:removed, "c-fresh"}

      assert %{status: :running} = Repo.reload!(busy)
      assert %{status: :stopped, container_id: nil} = Repo.reload!(gone)
      assert %{status: :stopped, container_id: nil} = Repo.reload!(idle)
      assert %{status: :running} = Repo.reload!(fresh)
    end

    test "stops a Mac's idle sandboxes through its rail-host, whatever Docker holds", %{project: project} do
      stub(Rail.Git, :sync_checkout, fn _task -> :ok end)
      long_ago = DateTime.shift(DateTime.utc_now(), hour: -1)
      {host, _token} = mac_host()
      connect_host(host.id, self())

      Req.Test.stub(Docker, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/info"} -> Req.Test.json(conn, %{"NCPU" => 4, "MemTotal" => 8 * 1024 ** 3})
          {"GET", "/containers/json"} -> conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"message" => "down"})
        end
      end)

      [%{id: idle_id} = idle, fresh] =
        for name <- ["mac-idle", "mac-fresh"] do
          issue =
            %Issue{}
            |> Issue.changeset(%{project_id: project.id, identifier: "BOO-#{name}", title: name, state: :todo})
            |> Repo.insert!()

          task =
            %Task{}
            |> Task.changeset(
              %{
                issue_id: issue.id,
                stage: :engineer,
                worktree_name: name,
                worktree_path: "/w/#{name}",
                scratch_path: "/s/#{name}"
              },
              project.id
            )
            |> Repo.insert!()

          started = if name == "mac-fresh", do: DateTime.utc_now(), else: long_ago

          Repo.insert!(%Sandbox{
            task_id: task.id,
            host_id: host.id,
            engine: :mac,
            status: :running,
            started_at: started
          })
        end

      Boot.reconcile()

      assert_received {:host_call, "stop", %{sandbox: ^idle_id}}
      refute_received {:host_call, "stop", _params}
      assert %{status: :stopped} = Repo.reload!(idle)
      assert %{status: :running} = Repo.reload!(fresh)
    end

    test "a process in a Mac sandbox lives while its sandbox does, and is settled once its host says it went", %{
      project: project,
      role: role
    } do
      Req.Test.stub(Docker, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/info"} -> Req.Test.json(conn, %{"NCPU" => 4, "MemTotal" => 8 * 1024 ** 3})
          {"GET", "/containers/json"} -> Req.Test.json(conn, [])
        end
      end)

      {host, _token} = mac_host()
      follower = spawn(fn -> Process.sleep(:infinity) end)
      stub(FollowerSupervisor, :start_follower, fn _os_process -> {:ok, follower} end)

      [%{id: up_id}, %{id: gone_id}] =
        for {name, status} <- [{"mac-up", :running}, {"mac-gone", :stopped}] do
          issue =
            %Issue{}
            |> Issue.changeset(%{project_id: project.id, identifier: "BOO-#{name}", title: name, state: :todo})
            |> Repo.insert!()

          task =
            %Task{}
            |> Task.changeset(
              %{
                issue_id: issue.id,
                stage: :engineer,
                worktree_name: name,
                worktree_path: "/w/#{name}",
                scratch_path: "/s/#{name}"
              },
              project.id
            )
            |> Repo.insert!()

          sandbox =
            Repo.insert!(%Sandbox{
              task_id: task.id,
              host_id: host.id,
              engine: :mac,
              status: status,
              started_at: DateTime.utc_now()
            })

          {:ok, run} =
            Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

          Repo.insert!(%OsProcess{
            run_id: run.id,
            task_id: task.id,
            sandbox_id: sandbox.id,
            runtime: :docker,
            kind: :setup,
            stream_path: "/dev/null",
            status: :running,
            started_at: DateTime.utc_now()
          })
        end

      adopted = Boot.reconcile()

      assert Enum.any?(adopted, &match?({:adopted_live, %OsProcess{id: ^up_id}, ^follower}, &1))
      assert Enum.any?(adopted, &match?({:adopted_dead, %OsProcess{id: ^gone_id}}, &1))
      Process.exit(follower, :kill)
    end

    test "brings a k8s host's sandboxes in line with its pods, and stops the ones left idle", %{
      project: project,
      role: role
    } do
      stub(Rail, :sandbox_runtime, fn -> :docker end)
      stub(Rail.Git, :sync_checkout, fn _task -> :ok end)
      follower = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(follower, :kill) end)
      stub(FollowerSupervisor, :start_follower, fn _os_process -> {:ok, follower} end)

      Req.Test.stub(Docker, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/info"} -> Req.Test.json(conn, %{"NCPU" => 4, "MemTotal" => 8 * 1024 ** 3})
          {"GET", "/containers/json"} -> Req.Test.json(conn, [])
        end
      end)

      kube = RailTest.FakeKube.start(%{nodes: [RailTest.FakeKube.node("pool-1", "8", "32Gi")]})
      host = k8s_host()
      long_ago = DateTime.shift(DateTime.utc_now(), hour: -1)
      exited = put_in(RailTest.FakeKube.ready(), ["containerStatuses", Access.at(0), "state"], %{"terminated" => %{}})

      [busy, gone, dead, failed, idle] =
        for name <- ["busy", "gone", "dead", "failed", "idle"] do
          issue =
            %Issue{}
            |> Issue.changeset(%{project_id: project.id, identifier: "BOO-k8s-#{name}", title: name, state: :todo})
            |> Repo.insert!()

          task =
            %Task{}
            |> Task.changeset(
              %{
                issue_id: issue.id,
                stage: :engineer,
                worktree_name: "k8s-#{name}",
                worktree_path: "/w/k8s-#{name}",
                scratch_path: "/s/k8s-#{name}"
              },
              project.id
            )
            |> Repo.insert!()

          sandbox =
            Repo.insert!(%Sandbox{
              task_id: task.id,
              host_id: host.id,
              engine: :k8s,
              image: "registry.test/rail/rail-sandbox:1",
              volume: "rail-#{name}",
              status: :running,
              container_id: "pod-#{name}",
              started_at: long_ago
            })

          labels = %{"railai.dev/sandbox" => sandbox.id}
          if name == "dead", do: RailTest.FakeKube.put_pod(kube, "pod-dead", labels, exited)
          if name == "failed", do: RailTest.FakeKube.put_pod(kube, "pod-failed", labels, %{"phase" => "Failed"})
          if name in ["busy", "idle"], do: RailTest.FakeKube.put_pod(kube, "pod-#{name}", labels)

          if name == "busy" do
            {:ok, run} =
              Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

            Repo.insert!(%OsProcess{
              run_id: run.id,
              task_id: task.id,
              sandbox_id: sandbox.id,
              runtime: :docker,
              kind: :setup,
              stream_path: "/dev/null",
              status: :running,
              started_at: DateTime.utc_now()
            })
          end

          sandbox
        end

      # A pod nobody owns goes, unless it is young enough to be one a sandbox is starting now.
      RailTest.FakeKube.put_pod(kube, "pod-stray", %{"railai.dev/sandbox" => "sbx_stray"})

      RailTest.FakeKube.put_pod(
        kube,
        "pod-starting",
        %{"railai.dev/sandbox" => "sbx_new"},
        RailTest.FakeKube.ready(),
        DateTime.utc_now()
      )

      # One whose age can't be read is no sandbox's starting one.
      RailTest.FakeKube.put_pod(kube, "pod-unread", %{"railai.dev/sandbox" => "sbx_unread"})
      RailTest.FakeKube.put_pod(kube, "pod-ageless", %{"railai.dev/sandbox" => "sbx_ageless"})

      RailTest.FakeKube.update(kube, fn state ->
        state
        |> put_in([:pods, "pod-unread", "metadata", "creationTimestamp"], "soon")
        |> update_in([:pods, "pod-ageless", "metadata"], &Map.delete(&1, "creationTimestamp"))
      end)

      Boot.reconcile()

      assert ["pod-busy", "pod-starting"] = kube |> RailTest.FakeKube.get(:pods) |> Map.keys() |> Enum.sort()
      assert %{status: :running, container_id: "pod-busy"} = Repo.reload!(busy)

      for sandbox <- [gone, dead, failed, idle],
          do: assert(%{status: :stopped, container_id: nil, token_hash: nil} = Repo.reload!(sandbox))
    end
  end
end
