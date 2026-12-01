defmodule Rail.Tools.Utils.LaunchSandboxTest do
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  @gib 1024 ** 3

  setup do
    # A role's prompt is read from the project's clone, which here is a plain folder rather than a repository.
    stub(Rail.Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    # An engineer turn that ends asks git whether it left uncommitted work; the worktree here is a plain directory.
    stub(Rail.Git, :worktree_dirty?, fn _worktree_path -> false end)

    test_pid = self()

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        # A sandbox's own Postgres, beside it, answers as soon as it is asked.
        {"DELETE", "/containers/rail-sbx_" <> _sidecar} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"POST", "/containers/" <> _id = path} when binary_part(path, byte_size(path) - 5, 5) == "/exec" ->
          Req.Test.json(conn, %{"Id" => "pg-ready"})

        {"POST", "/exec/pg-ready/start"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"GET", "/exec/pg-ready/json"} ->
          Req.Test.json(conn, %{"ExitCode" => 0})

        # A sandbox that has started before has its scratch folder's disk already.
        {"GET", "/volumes/" <> _name} ->
          Req.Test.json(conn, %{})

        {"GET", "/info"} ->
          Req.Test.json(conn, %{"NCPU" => 16, "MemTotal" => 64 * @gib, "Architecture" => "aarch64"})

        # A project's own image: a registry that has no "missing" one, whose "launch" is at one digest.
        {"POST", "/images/create"} ->
          %{"fromImage" => ref} = URI.decode_query(conn.query_string)
          send(test_pid, {:pulled, ref})

          if ref =~ "missing",
            do: Plug.Conn.send_resp(conn, 200, ~s({"status":"Pulling"}\n{"error":"manifest unknown"})),
            else: Plug.Conn.send_resp(conn, 200, ~s({"status":"Downloaded newer image"}))

        {"GET", "/images/" <> _ref} ->
          Req.Test.json(conn, %{"Id" => "sha256:local", "RepoDigests" => ["registry.example/launch@sha256:feed"]})

        {"POST", "/volumes/create"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:volume, Jason.decode!(body)})
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})

        {"POST", "/containers/create"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:created, conn.query_string, Jason.decode!(body)})
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"Id" => "c0ffee"})

        {"PUT", "/containers/c0ffee/archive"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:archive, conn.query_string, body})
          Plug.Conn.send_resp(conn, 200, "")

        {"POST", "/containers/c0ffee/update"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:updated, Jason.decode!(body)})
          Req.Test.json(conn, %{})

        {"POST", "/containers/c0ffee/start"} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"GET", "/containers/c0ffee/json"} ->
          Req.Test.json(conn, %{"State" => %{"Running" => true}})

        {"POST", "/containers/c0ffee/stop"} ->
          send(test_pid, :stopped)
          Plug.Conn.send_resp(conn, 204, "")

        {"DELETE", "/containers/c0ffee"} ->
          send(test_pid, :removed)
          Plug.Conn.send_resp(conn, 204, "")
      end
    end)

    stub(Rail, :sandbox_runtime, fn -> :docker end)
    stub(Rail.Git, :sync_checkout, fn _task -> :ok end)

    # The project's clone, the task's folder and the toolchain each of its own, so a sandbox's mounts are this test's.
    tmp_dir = Path.join(System.tmp_dir!(), "launch_sandbox_#{System.unique_integer([:positive])}")
    clone_path = Path.join(tmp_dir, "clone")
    task_dir = Path.join(tmp_dir, "launch-1")
    worktree_path = Path.join(task_dir, "repo")
    scratch_path = Path.join(tmp_dir, "scratch")
    mise_dir = Path.join(tmp_dir, "mise")
    git_dir = Path.join(worktree_path, ".git")
    runner_dir = Path.join(tmp_dir, "runner")
    Enum.each([clone_path, scratch_path, mise_dir, runner_dir], &File.mkdir_p!/1)
    File.mkdir_p!(Path.join(runner_dir, "linux-arm64"))
    File.write!(Path.join([runner_dir, "linux-arm64", "rail-runner"]), "#!runner")
    on_exit(fn -> File.rm_rf(tmp_dir) end)
    stub(Rail, :mise_data_dir, fn -> mise_dir end)
    stub(Rail, :runner_dir, fn -> runner_dir end)

    key = "LCH#{System.unique_integer([:positive])}"

    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Launch",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        clone_path: clone_path
      })

    model = "claude-launch-#{System.unique_integer([:positive])}"

    {:ok, backend} =
      Tools.create_backend(system_scope(), %{name: :claude, executable_path: "/usr/bin/true", models: [%{id: model}]})

    backend = Repo.update!(Backend.usage_changeset(backend, %{name: :claude, status: :ready}))
    config_dir = Backend.config_dir(backend)
    on_exit(fn -> File.rm_rf(config_dir) end)

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        stage: :engineer,
        cli: :claude,
        name: "Engineer",
        model: model,
        reserved_cpus: 2,
        system_prompt: "Build it."
      })

    issue =
      %Issue{}
      |> Issue.changeset(%{
        project_id: project.id,
        identifier: "#{key}-1",
        title: "Launch Issue",
        state: :todo
      })
      |> Repo.insert!()

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          worktree_name: "launch-1",
          worktree_path: worktree_path,
          scratch_path: scratch_path,
          worktree_slot: 3
        },
        project.id
      )
      |> Repo.insert!()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :starting, started_at: DateTime.utc_now()})

    %{
      backend: backend,
      clone_path: clone_path,
      config_dir: config_dir,
      git_dir: git_dir,
      mise_dir: mise_dir,
      project: project,
      role: role,
      run: run,
      scratch_path: scratch_path,
      task_dir: task_dir,
      worktree_path: worktree_path
    }
  end

  test "runs the turn in its task's sandbox, which the runner dials Rail from, with what it needs and none of Rail's own",
       %{run: run, worktree_path: worktree_path} do
    reject(Tools, :spawn_os_process, 3)

    assert {:ok,
            %OsProcess{status: :running, runtime: :docker, container_id: "c0ffee", sandbox_id: "sbx_" <> _id} = os_process} =
             Tools.start_os_process(run, ["-p", "Build it."])

    assert_received {:created, "name=rail-sbx_" <> _name, %{"Env" => runner_env} = body}

    assert %{"Entrypoint" => ["/opt/rail/rail-runner"], "Cmd" => [], "User" => "0:0", "Image" => "rail-sandbox:latest"} =
             body

    assert "RAIL_SANDBOX_URL=ws://localhost:4000/sandbox/socket" in runner_env
    assert [_token] = for("RAIL_SANDBOX_TOKEN=" <> token <- runner_env, do: token)

    # The runner starts the turn once its Follower asks, from what the row keeps until then.
    # The prompt goes on stdin, as it does beside Rail.
    %{
      "argv" => ["/usr/bin/true" | _args],
      "env" => env,
      "cwd" => ^worktree_path,
      "stderr" => "separate",
      "stdin" => stdin
    } =
      Jason.decode!(Repo.reload!(os_process).launch)

    assert Base.decode64!(stdin) =~ "Build it."

    assert %{
             "RAIL_PORT_BASE" => "20300",
             "RAIL_WORKTREE_SLOT" => "3",
             "RAIL_MCP_TOKEN" => "" <> _token,
             "PATH" => "" <> _path
           } = env

    refute Map.has_key?(env, "RAIL_CLONE_PATH")
    refute Enum.any?(["MIX_ENV", "DATABASE_URL", "SECRET_KEY_BASE"], &Map.has_key?(env, &1))
    assert env["ERL_FLAGS"] == System.get_env("ERL_FLAGS")
  end

  test "a task's sandbox keeps its checkout and its scratch folder on volumes of its own, and binds nothing", %{
    run: run,
    scratch_path: scratch_path,
    worktree_path: worktree_path
  } do
    assert {:ok, %OsProcess{kind: :agent, sandbox_id: sandbox_id}} = Tools.start_os_process(run, ["-p", "Build it."])

    assert_received {:volume, %{"Name" => volume, "Labels" => %{"dev.railai.task-sandbox" => ^sandbox_id}}}
    assert_received {:created, _name, %{"HostConfig" => host_config}}
    refute Map.has_key?(host_config, "Binds")
    refute Map.has_key?(host_config, "Tmpfs")

    assert host_config["Mounts"] == [
             %{"Type" => "volume", "Source" => volume, "Target" => worktree_path},
             %{"Type" => "volume", "Source" => "#{volume}-scratch", "Target" => scratch_path}
           ]

    assert %Sandbox{status: :starting, container_id: "c0ffee", token_hash: <<_hash::binary-32>>} =
             Repo.get!(Sandbox, sandbox_id)
  end

  test "a task's sandbox is on the sandbox network, with a Postgres of its own in its namespace that answers first", %{
    run: run
  } do
    assert {:ok, %OsProcess{sandbox_id: sandbox_id}} = Tools.start_os_process(run, ["-p", "Build it."])

    assert_received {:created, "name=rail-" <> _sandbox, %{"HostConfig" => %{"NetworkMode" => "rail-sandboxes"}}}
    postgres = "name=rail-#{sandbox_id}-postgres"
    volume = "rail-#{sandbox_id}-postgres"

    assert_received {:created, ^postgres,
                     %{
                       "Image" => "pgvector/pgvector:pg17-trixie",
                       "Cmd" => ["postgres", "-c", "listen_addresses=localhost" | _flags],
                       "Labels" => %{"dev.railai.sidecar" => ^sandbox_id},
                       "HostConfig" => %{
                         "NetworkMode" => "container:c0ffee",
                         "Mounts" => [%{"Type" => "volume", "Source" => ^volume}]
                       }
                     }}

    assert_received {:volume, %{"Name" => ^volume}}
  end

  test "a sandbox whose Postgres is still starting waits for it, and one that never answers starts nothing", %{
    run: run
  } do
    test_pid = self()
    {:ok, answers} = Agent.start_link(fn -> [2, 0] end)
    stub(Rail, :sandbox_postgres_ready_ms, fn -> 5_000 end)

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/volumes/" <> _name} ->
          Req.Test.json(conn, %{})

        {"GET", "/info"} ->
          Req.Test.json(conn, %{"NCPU" => 16, "MemTotal" => 64 * @gib, "Architecture" => "aarch64"})

        {"POST", "/volumes/create"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})

        {"POST", "/containers/create"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"Id" => "c0ffee"})

        {"PUT", "/containers/c0ffee/archive"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"POST", "/containers/c0ffee/start"} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"DELETE", "/" <> _container_or_volume} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"POST", "/containers/c0ffee/exec"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:asked, Jason.decode!(body)["Cmd"]})
          Req.Test.json(conn, %{"Id" => "pg"})

        {"POST", "/exec/pg/start"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"GET", "/exec/pg/json"} ->
          case Agent.get_and_update(answers, fn [now | rest] -> {now, if(rest == [], do: [now], else: rest)} end) do
            :refused -> conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"message" => "exec failed"})
            code -> Req.Test.json(conn, %{"ExitCode" => code})
          end
      end
    end)

    assert {:ok, %OsProcess{status: :running}} = Tools.start_os_process(run, ["-p", "Build it."])
    # As the exec's UID, which the image has no user for, pg_isready needs a role named.
    assert_received {:asked, ["pg_isready", "-q", "-h", "127.0.0.1", "-U", "postgres"]}
    assert_received {:asked, _again}

    Agent.update(answers, fn _ready -> [2] end)
    stub(Rail, :sandbox_postgres_ready_ms, fn -> 0 end)
    task = Repo.preload(run, :task).task
    Tools.end_task_sandbox(task)

    assert {:error, {:spawn_failed, "The sandbox's Postgres did not answer in time", _run}} =
             Tools.start_os_process(run, ["-p", "Build it."])

    # A Docker that cannot run the check fails the start too.
    Agent.update(answers, fn _ready -> [:refused] end)
    Tools.end_task_sandbox(task)

    assert {:error, {:spawn_failed, {:docker_api_error, 500, _body}, _run}} =
             Tools.start_os_process(run, ["-p", "Build it."])
  end

  test "an agent's Claude keeps no login: it reaches its account through the runner, with the checkout trusted", %{
    run: run,
    worktree_path: worktree_path
  } do
    assert {:ok, %OsProcess{kind: :agent} = os_process} = Tools.start_os_process(run, ["-p", "Build it."])

    assert %{"claude" => true, "env" => env, "files" => [config]} = Jason.decode!(Repo.reload!(os_process).launch)
    assert env["CLAUDE_CONFIG_DIR"] == "/tmp/rail-claude"
    assert env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] == "1"
    refute Map.has_key?(env, "RAIL_MCP_URL")
    assert %{"path" => "/tmp/rail-claude/.claude.json", "mode" => 0o600, "data" => data} = config

    assert %{"projects" => %{^worktree_path => %{"hasTrustDialogAccepted" => true}}} =
             data |> Base.decode64!() |> Jason.decode!()
  end

  test "an agent turn finds what Rail wrote for it in its scratch folder, and none of what is Rail's alone", %{
    run: run,
    scratch_path: scratch_path
  } do
    for {path, data} <- [
          {"design/manifest.json", "{}"},
          {"design/plan-a.html", "the designer's own"},
          {"qa/evidence/F-1/1-log.txt", "log"},
          {"reports/qa.md", "report"},
          {"attachments/a.png", "png"},
          {"demo/frames/1.jpg", "Rail's alone"},
          {"reviews/big.json", :binary.copy("x", 10 * 1_048_576 + 1)}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(scratch_path, path)))
      File.write!(Path.join(scratch_path, path), data)
    end

    assert {:ok, %OsProcess{} = os_process} =
             Tools.start_os_process(run, ["-p", "Build it.", "--append-system-prompt", "Be brief."])

    %{"argv" => argv, "files" => files} = Jason.decode!(Repo.reload!(os_process).launch)
    [system_prompt] = for {"--append-system-prompt-file", path} <- Enum.zip(argv, tl(argv)), do: path
    sent = Map.new(files, &{&1["path"], Base.decode64!(&1["data"])})

    assert sent[system_prompt] == "Be brief."
    assert sent[Path.join(scratch_path, "design/manifest.json")] == "{}"
    assert sent[Path.join(scratch_path, "qa/evidence/F-1/1-log.txt")] == "log"
    assert sent[Path.join(scratch_path, "reports/qa.md")] == "report"
    assert sent[Path.join(scratch_path, "attachments/a.png")] == "png"
    refute Map.has_key?(sent, Path.join(scratch_path, "design/plan-a.html"))
    refute Map.has_key?(sent, Path.join(scratch_path, "demo/frames/1.jpg"))
    refute Map.has_key?(sent, Path.join(scratch_path, "reviews/big.json"))
  end

  test "a design turn gets a copy of Rail's design kit in its scratch folder, and no other turn does", %{
    project: project,
    role: role,
    run: run,
    scratch_path: scratch_path
  } do
    kit = Path.join(scratch_path, "../kit-source")
    File.mkdir_p!(kit)
    File.write!(Path.join(kit, "tailwind.js"), "tw")
    assert Rail.design_kit_dir() =~ ~r{priv/static/design-kit$}
    stub(Rail, :design_kit_dir, fn -> kit end)

    {:ok, plan} =
      Roles.create_role(system_scope(), project, %{
        stage: :plan,
        cli: :claude,
        name: "Plan",
        model: role.model,
        system_prompt: "Plan it."
      })

    {:ok, plan_run} =
      Pipeline.create_run(%{task_id: run.task_id, role_id: plan.id, status: :starting, started_at: DateTime.utc_now()})

    assert {:ok, %OsProcess{} = designing} =
             Tools.start_os_process(Repo.preload(plan_run, [:role, task: :project]), ["-p", "Design it."])

    sent = Map.new(Jason.decode!(Repo.reload!(designing).launch)["files"], &{&1["path"], &1["data"]})
    assert Base.decode64!(sent[Path.join([scratch_path, "design-kit", "tailwind.js"])]) == "tw"

    assert {:ok, %OsProcess{} = building} = Tools.start_os_process(run, ["-p", "Build it."])
    refute Enum.any?(Jason.decode!(Repo.reload!(building).launch)["files"], &(&1["path"] =~ "design-kit"))
  end

  test "a turn that resumes a conversation finds it where its CLI looks, put back from the account's copy", %{
    backend: backend,
    run: run,
    worktree_path: worktree_path
  } do
    session_dir = Backend.session_dir(backend, worktree_path)
    File.mkdir_p!(session_dir)
    File.write!(Path.join(session_dir, "conv-1.jsonl"), ~s({"type":"user"}\n))

    {:ok, run} = Pipeline.update_run(run, %{conversation_id: "conv-1"})

    assert {:ok, %OsProcess{} = os_process} =
             Tools.start_os_process(run, ["-p", "Go on.", "--resume", "conv-1"])

    assert %{"files" => [_config, transcript]} = Jason.decode!(Repo.reload!(os_process).launch)
    assert transcript["path"] == Path.join(Backend.sandbox_session_dir(worktree_path), "conv-1.jsonl")
    assert Base.decode64!(transcript["data"]) == ~s({"type":"user"}\n)
  end

  test "the runner for the host's architecture is put in the container before it starts", %{run: run} do
    assert {:ok, %OsProcess{}} = Tools.start_os_process(run, ["-p", "Build it."])

    assert_received {:archive, "path=%2F", tar}
    tmp = Path.join(System.tmp_dir!(), "runner_tar_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    :ok = :erl_tar.extract({:binary, tar}, cwd: String.to_charlist(tmp))
    assert File.read!(Path.join(tmp, "opt/rail/rail-runner")) == "#!runner"
    assert Bitwise.band(File.stat!(Path.join(tmp, "opt/rail/rail-runner")).mode, 0o777) == 0o755
  end

  test "a host with no runner for its architecture starts nothing, and says which file is missing", %{run: run} do
    stub(Rail, :runner_dir, fn -> "/nonexistent/runner" end)

    assert {:error, {:spawn_failed, "/nonexistent/runner/linux-arm64/rail-runner: no such file or directory", _run}} =
             Tools.start_os_process(run, ["-p", "x"])

    refute_received {:created, _name, _body}
  end

  test "setup and CI run in the sandbox the task already has, weighed by what they all reserve", %{run: run} do
    assert {:ok, %OsProcess{kind: :setup, sandbox_id: sandbox_id}} =
             Tools.start_command_process(run, :setup, "./setup.sh")

    assert_received {:created, _name, %{"HostConfig" => %{"CpuShares" => 2048}}}
    assert_received {:created, "name=rail-sbx_" <> _postgres, %{"Image" => "pgvector/" <> _tag}}

    assert {:ok, %OsProcess{kind: :ci, sandbox_id: ^sandbox_id} = ci} =
             Tools.start_command_process(run, :ci, "mix test", reserved_cpus: 1)

    refute_received {:created, _name, _body}
    assert_received {:updated, %{"CpuShares" => 3072}}
    assert %{"stderr" => "merge", "argv" => ["/bin/sh", "-c", _script]} = Jason.decode!(Repo.reload!(ci).launch)
  end

  test "a sandbox other than the engineer's resets its checkout to the commit each command is for", %{
    run: run,
    worktree_path: worktree_path
  } do
    {:ok, _task} = Task |> Repo.get!(run.task_id) |> Task.changeset(%{sandbox_platform: :ios}) |> Repo.update()

    assert {:ok, %OsProcess{kind: :ci, platform: :web} = ci} =
             Tools.start_command_process(run, :ci, "mix test", platform: :web, head_sha: "abc123")

    assert %{"checkout" => %{"path" => ^worktree_path, "branch" => "launch-1", "head" => "abc123"}} =
             Jason.decode!(Repo.reload!(ci).launch)
  end

  test "a command gets no way to Claude", %{run: run} do
    assert {:ok, %OsProcess{kind: :setup} = setup} = Tools.start_command_process(run, :setup, "./setup.sh")

    assert %{"claude" => false, "files" => [], "env" => env} = Jason.decode!(Repo.reload!(setup).launch)
    refute Map.has_key?(env, "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC")
  end

  test "a task from before sandboxes had disks gets a copy of its checkout on its first", %{
    git_dir: git_dir,
    run: run,
    worktree_path: worktree_path
  } do
    File.mkdir_p!(git_dir)
    test_pid = self()

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        # A sandbox's own Postgres, beside it, answers as soon as it is asked.
        {"DELETE", "/containers/rail-sbx_" <> _sidecar} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"POST", "/containers/" <> _id = path} when binary_part(path, byte_size(path) - 5, 5) == "/exec" ->
          Req.Test.json(conn, %{"Id" => "pg-ready"})

        {"POST", "/exec/pg-ready/start"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"GET", "/exec/pg-ready/json"} ->
          Req.Test.json(conn, %{"ExitCode" => 0})

        # A sandbox that has started before has its scratch folder's disk already.
        {"GET", "/volumes/" <> _name} ->
          Req.Test.json(conn, %{})

        {"GET", "/info"} ->
          Req.Test.json(conn, %{"NCPU" => 16, "MemTotal" => 64 * @gib, "Architecture" => "x86_64"})

        {"POST", "/volumes/create"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})

        {"POST", "/containers/create"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          body = Jason.decode!(body)
          send(test_pid, {:created, body})
          id = if body["Cmd"] == ["cp", "-a", "/from/.", "/to/"], do: "seeder", else: "c0ffee"
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"Id" => id})

        {"GET", "/containers/seeder/json"} ->
          Req.Test.json(conn, %{"State" => %{"Status" => "exited", "ExitCode" => 0}})

        {"POST", "/containers/" <> _start} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"PUT", "/containers/c0ffee/archive"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"DELETE", "/containers/" <> id} ->
          send(test_pid, {:removed, id})
          Plug.Conn.send_resp(conn, 204, "")

        {"GET", "/containers/c0ffee/json"} ->
          Req.Test.json(conn, %{"State" => %{"Running" => true}})
      end
    end)

    File.mkdir_p!(Path.join(Rail.runner_dir(), "linux-amd64"))
    File.write!(Path.join([Rail.runner_dir(), "linux-amd64", "rail-runner"]), "#!runner")

    assert {:ok, %OsProcess{status: :running}} = Tools.start_os_process(run, ["-p", "Build it."])

    assert_received {:created, %{"HostConfig" => %{"Binds" => [seed_bind], "Mounts" => [%{"Target" => "/to"}]}}}
    assert seed_bind == "#{worktree_path}:/from:ro"
    assert_received {:removed, "seeder"}
    assert_received {:created, %{"Entrypoint" => ["/opt/rail/rail-runner"]}}
  end

  test "a sandbox's scratch folder gets a disk of its own, as a copy of Rail's, owned by the user commands run as", %{
    run: run,
    scratch_path: scratch_path
  } do
    test_pid = self()
    File.write!(Path.join(scratch_path, "server.log"), "kept")

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        # A sandbox's own Postgres, beside it, answers as soon as it is asked.
        {"DELETE", "/containers/rail-sbx_" <> _sidecar} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"POST", "/containers/" <> _id = path} when binary_part(path, byte_size(path) - 5, 5) == "/exec" ->
          Req.Test.json(conn, %{"Id" => "pg-ready"})

        {"POST", "/exec/pg-ready/start"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"GET", "/exec/pg-ready/json"} ->
          Req.Test.json(conn, %{"ExitCode" => 0})

        {"GET", "/volumes/" <> name} ->
          send(test_pid, {:asked, name})
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "no such volume"})

        {"GET", "/info"} ->
          Req.Test.json(conn, %{"NCPU" => 16, "MemTotal" => 64 * @gib, "Architecture" => "aarch64"})

        {"POST", "/volumes/create"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:volume, Jason.decode!(body)})
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})

        {"POST", "/containers/create"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          body = Jason.decode!(body)
          send(test_pid, {:created, body})
          id = if match?(["sh", "-c", _script], body["Cmd"]), do: "seeder", else: "c0ffee"
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"Id" => id})

        {"GET", "/containers/seeder/json"} ->
          Req.Test.json(conn, %{"State" => %{"Status" => "exited", "ExitCode" => 0}})

        {"POST", "/containers/" <> _start} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"PUT", "/containers/c0ffee/archive"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"DELETE", "/containers/" <> id} ->
          send(test_pid, {:removed, id})
          Plug.Conn.send_resp(conn, 204, "")

        {"GET", "/containers/c0ffee/json"} ->
          Req.Test.json(conn, %{"State" => %{"Running" => true}})
      end
    end)

    assert {:ok, %OsProcess{status: :running, sandbox_id: sandbox_id}} = Tools.start_os_process(run, ["-p", "Build it."])
    scratch_volume = "rail-#{sandbox_id}-scratch"
    assert_received {:asked, ^scratch_volume}
    assert_received {:volume, %{"Name" => ^scratch_volume, "Labels" => %{"dev.railai.task-sandbox" => ^sandbox_id}}}

    assert_received {:created,
                     %{
                       "Cmd" => ["sh", "-c", "cp -a /from/. /to/ && chown 1000:1000 /to"],
                       "HostConfig" => %{"Binds" => [seed_bind], "Mounts" => [%{"Source" => ^scratch_volume}]}
                     }}

    assert seed_bind == "#{scratch_path}:/from:ro"
    assert_received {:removed, "seeder"}
    assert_received {:created, %{"Entrypoint" => ["/opt/rail/rail-runner"]}}
  end

  test "a scratch disk Docker cannot say it has, or cannot copy into, starts nothing", %{run: run} do
    for {volume, seeder, said} <- [
          {&Plug.Conn.send_resp(&1, 500, "down"), 0, "down"},
          {&(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{})), 2,
           "scratch folder onto its sandbox's disk exited with 2"}
        ] do
      Req.Test.stub(Docker, fn conn ->
        case {conn.method, conn.request_path} do
          # A sandbox's own Postgres, beside it, answers as soon as it is asked.
          {"DELETE", "/containers/rail-sbx_" <> _sidecar} ->
            Plug.Conn.send_resp(conn, 204, "")

          {"POST", "/containers/" <> _id = path} when binary_part(path, byte_size(path) - 5, 5) == "/exec" ->
            Req.Test.json(conn, %{"Id" => "pg-ready"})

          {"POST", "/exec/pg-ready/start"} ->
            Plug.Conn.send_resp(conn, 200, "")

          {"GET", "/exec/pg-ready/json"} ->
            Req.Test.json(conn, %{"ExitCode" => 0})

          {"GET", "/volumes/" <> _name} ->
            volume.(conn)

          {"GET", "/info"} ->
            Req.Test.json(conn, %{"NCPU" => 16, "MemTotal" => 64 * @gib, "Architecture" => "aarch64"})

          {"POST", "/volumes/create"} ->
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})

          {"POST", "/containers/create"} ->
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"Id" => "seeder"})

          {"POST", "/containers/seeder/start"} ->
            Plug.Conn.send_resp(conn, 204, "")

          {"GET", "/containers/seeder/json"} ->
            Req.Test.json(conn, %{"State" => %{"Status" => "exited", "ExitCode" => seeder}})

          {"DELETE", "/containers/seeder"} ->
            Plug.Conn.send_resp(conn, 204, "")
        end
      end)

      assert {:error, {:spawn_failed, reason, _run}} = Tools.start_os_process(run, ["-p", "Build it."])
      assert inspect(reason) =~ said
    end
  end

  test "a copy of an old checkout that fails starts nothing, saying how it exited", %{git_dir: git_dir, run: run} do
    File.mkdir_p!(git_dir)

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        # A sandbox's own Postgres, beside it, answers as soon as it is asked.
        {"DELETE", "/containers/rail-sbx_" <> _sidecar} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"POST", "/containers/" <> _id = path} when binary_part(path, byte_size(path) - 5, 5) == "/exec" ->
          Req.Test.json(conn, %{"Id" => "pg-ready"})

        {"POST", "/exec/pg-ready/start"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"GET", "/exec/pg-ready/json"} ->
          Req.Test.json(conn, %{"ExitCode" => 0})

        # A sandbox that has started before has its scratch folder's disk already.
        {"GET", "/volumes/" <> _name} ->
          Req.Test.json(conn, %{})

        {"GET", "/info"} ->
          Req.Test.json(conn, %{"NCPU" => 16, "MemTotal" => 64 * @gib, "Architecture" => "aarch64"})

        {"POST", "/volumes/create"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})

        {"POST", "/containers/create"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"Id" => "seeder"})

        {"POST", "/containers/seeder/start"} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"GET", "/containers/seeder/json"} ->
          Req.Test.json(conn, %{"State" => %{"Status" => "exited", "ExitCode" => 1}})

        {"DELETE", "/containers/seeder"} ->
          Plug.Conn.send_resp(conn, 204, "")
      end
    end)

    assert {:error, {:spawn_failed, "Copying the task's checkout onto its sandbox's disk exited with 1", _run}} =
             Tools.start_os_process(run, ["-p", "x"])
  end

  test "a copy of an old checkout is waited on while it runs, and one Docker loses starts nothing", %{
    git_dir: git_dir,
    run: run
  } do
    File.mkdir_p!(git_dir)
    {:ok, looked} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        # A sandbox's own Postgres, beside it, answers as soon as it is asked.
        {"DELETE", "/containers/rail-sbx_" <> _sidecar} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"POST", "/containers/" <> _id = path} when binary_part(path, byte_size(path) - 5, 5) == "/exec" ->
          Req.Test.json(conn, %{"Id" => "pg-ready"})

        {"POST", "/exec/pg-ready/start"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"GET", "/exec/pg-ready/json"} ->
          Req.Test.json(conn, %{"ExitCode" => 0})

        # A sandbox that has started before has its scratch folder's disk already.
        {"GET", "/volumes/" <> _name} ->
          Req.Test.json(conn, %{})

        {"GET", "/info"} ->
          Req.Test.json(conn, %{"NCPU" => 16, "MemTotal" => 64 * @gib, "Architecture" => "aarch64"})

        {"POST", "/volumes/create"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})

        {"POST", "/containers/create"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"Id" => "seeder"})

        {"POST", "/containers/seeder/start"} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"GET", "/containers/seeder/json"} ->
          if Agent.get_and_update(looked, &{&1, &1 + 1}) == 0,
            do: Req.Test.json(conn, %{"State" => %{"Status" => "running"}}),
            else: conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "gone"})

        {"DELETE", "/containers/seeder"} ->
          Plug.Conn.send_resp(conn, 204, "")
      end
    end)

    assert {:error, {:spawn_failed, {:docker_api_error, 404, _body}, _run}} = Tools.start_os_process(run, ["-p", "x"])
    assert Agent.get(looked, & &1) == 2
  end

  test "toolchains come from the host's volume, read-only, where one is set", %{mise_dir: mise_dir, run: run} do
    stub(Rail, :toolchain_volume, fn -> "rail-mise" end)

    assert {:ok, %OsProcess{}} = Tools.start_os_process(run, ["-p", "Build it."])
    assert_received {:created, _name, %{"HostConfig" => %{"Mounts" => [_checkout, _scratch, toolchain]}}}
    assert toolchain == %{"Type" => "volume", "Source" => "rail-mise", "Target" => mise_dir, "ReadOnly" => true}
  end

  test "a project's own image is pinned by its digest, and carries its toolchains: no volume, none of Rail's mise folders",
       %{project: project, run: run} do
    stub(Rail, :toolchain_volume, fn -> "rail-mise" end)
    Repo.update!(Ecto.Changeset.change(project, sandbox_image: "registry.example/launch:main"))
    rail_mise = %{"MISE_DATA_DIR" => "/srv/rail/mise", "MISE_TRUSTED_CONFIG_PATHS" => "/srv/rail/tasks"}

    assert {:ok, %OsProcess{sandbox_id: sandbox_id} = ci} =
             Tools.start_command_process(run, :ci, "mix test", env: rail_mise, reserved_cpus: 2)

    assert_received {:pulled, "registry.example/launch:main"}

    assert_received {:created, "name=rail-sbx_" <> _name,
                     %{"Image" => "registry.example/launch@sha256:feed", "HostConfig" => %{"Mounts" => mounts}}}

    assert [%{"Target" => _checkout}, %{"Target" => _scratch}] = mounts
    assert %Sandbox{project_image: true, image: "registry.example/launch@sha256:feed"} = Repo.get!(Sandbox, sandbox_id)

    assert %{"env" => env} = Jason.decode!(Repo.reload!(ci).launch)
    refute Map.has_key?(env, "MISE_DATA_DIR")
    assert env["MISE_TRUSTED_CONFIG_PATHS"] == "/srv/rail/tasks"
  end

  test "a task keeps the image its sandbox was pinned to however its project's moves on, as long as the sandbox lives",
       %{project: project, run: run} do
    Repo.update!(Ecto.Changeset.change(project, sandbox_image: "registry.example/launch:main"))
    assert {:ok, %OsProcess{sandbox_id: sandbox_id}} = Tools.start_os_process(run, ["-p", "Build it."])
    assert_received {:pulled, "registry.example/launch:main"}
    assert_received {:created, "name=rail-sbx_" <> _name, %{"Image" => "registry.example/launch@sha256:feed"}}

    Repo.update!(Ecto.Changeset.change(project, sandbox_image: "registry.example/launch:other"))

    # Its next container, after the last one stopped, comes from the same digest, which the host still has.
    sandbox_id
    |> then(&Repo.get!(Sandbox, &1))
    |> Sandbox.changeset(%{status: :stopped, container_id: nil})
    |> Repo.update!()

    assert {:ok, %OsProcess{sandbox_id: ^sandbox_id}} =
             Tools.start_command_process(run, :ci, "mix test", reserved_cpus: 2)

    refute_received {:pulled, _ref}
    assert_received {:created, "name=rail-sbx_" <> _name, %{"Image" => "registry.example/launch@sha256:feed"}}
  end

  test "a project's own image that can't be pulled starts nothing, and says why", %{project: project, run: run} do
    Repo.update!(Ecto.Changeset.change(project, sandbox_image: "registry.example/missing:main"))

    assert {:error, {:spawn_failed, {:pull_failed, "manifest unknown"}, _run}} =
             Tools.start_os_process(run, ["-p", "Build it."])

    refute_received {:created, _name, _body}
    assert Repo.all(Sandbox) == []
  end

  # ExUnit runs twice as many cases as the BEAM has schedulers, so CI's are held
  # to its reservation; a flag the project passes comes after, where it wins.
  test "a CI command's BEAM runs as many schedulers as it reserves, not its role", %{run: run} do
    assert {:ok, %OsProcess{kind: :ci, reserved_cpus: 4} = ci} =
             Tools.start_command_process(run, :ci, "mix test", env: %{"ERL_FLAGS" => "+sbwt none"}, reserved_cpus: 4)

    assert %{"env" => %{"ERL_FLAGS" => "+S 4:4 +sbwt none"}} = Jason.decode!(Repo.reload!(ci).launch)
  end

  # The machine has 16 CPUs, keeps 3 back and gives the shared browser 2, so the
  # other 11 are the sandbox's to use while idle; its reservation is its weight
  # when others want them too.
  test "weighs the sandbox's CPUs by its reservation up to what the machine can spare, and leaves its memory unlimited",
       %{run: run} do
    stub(Rail, :sandbox_headroom_cpus, fn -> 3 end)
    stub(Rail, :browser_cpus, fn -> 2 end)

    assert {:ok, %OsProcess{reserved_cpus: 2}} = Tools.start_os_process(run, ["-p", "Build it."])

    assert_received {:created, _name, %{"HostConfig" => host_config}}
    assert %{"CpuShares" => 2048, "NanoCpus" => 11_000_000_000, "OomScoreAdj" => 500} = host_config
    refute Map.has_key?(host_config, "Memory")
  end

  test "weighs a sandbox that reserves part of a CPU by that part", %{run: run} do
    {:ok, _role} = Roles.update_role(system_scope(), Repo.preload(run, :role).role, %{reserved_cpus: 0.5})

    assert {:ok, %OsProcess{reserved_cpus: 0.5}} = Tools.start_os_process(run, ["-p", "Build it."])

    assert_received {:created, _name, %{"HostConfig" => %{"CpuShares" => 512}}}
  end

  test "a sandbox Docker will not start fails the run with why, and leaves no container behind", %{run: run} do
    test_pid = self()

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        # A sandbox's own Postgres, beside it, answers as soon as it is asked.
        {"DELETE", "/containers/rail-sbx_" <> _sidecar} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"POST", "/containers/" <> _id = path} when binary_part(path, byte_size(path) - 5, 5) == "/exec" ->
          Req.Test.json(conn, %{"Id" => "pg-ready"})

        {"POST", "/exec/pg-ready/start"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"GET", "/exec/pg-ready/json"} ->
          Req.Test.json(conn, %{"ExitCode" => 0})

        # A sandbox that has started before has its scratch folder's disk already.
        {"GET", "/volumes/" <> _name} ->
          Req.Test.json(conn, %{})

        {"GET", "/info"} ->
          Req.Test.json(conn, %{"NCPU" => 16, "MemTotal" => 64 * @gib, "Architecture" => "arm64"})

        {"POST", "/volumes/create"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})

        {"POST", "/containers/create"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"Id" => "c0ffee"})

        {"PUT", "/containers/c0ffee/archive"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"POST", "/containers/c0ffee/start"} ->
          conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"message" => "no such image"})

        {"DELETE", "/containers/c0ffee"} ->
          send(test_pid, :removed)
          Plug.Conn.send_resp(conn, 204, "")
      end
    end)

    assert {:error, {:spawn_failed, {:docker_api_error, 500, _body}, %Run{status: :finished, error: error}}} =
             Tools.start_os_process(run, ["-p", "x"])

    assert error =~ "Could not start its sandbox: {:docker_api_error, 500"
    assert_received :removed
    assert [%OsProcess{status: :finished, ended_reason: :failed_to_start}] = Tools.list_os_processes(run_id: run.id)
    assert [%Sandbox{status: :stopped, container_id: nil}] = Repo.all(Sandbox)
  end

  test "an agent turn joins its task's busy sandbox whatever account it is on", %{run: run} do
    assert {:ok, %OsProcess{kind: :setup, sandbox_id: sandbox_id}} =
             Tools.start_command_process(run, :setup, "./setup.sh")

    assert_received {:created, _name, _body}
    assert_received {:created, "name=rail-sbx_" <> _postgres, %{"Image" => "pgvector/" <> _tag}}

    assert {:ok, %OsProcess{kind: :agent, status: :running, sandbox_id: ^sandbox_id}} =
             Tools.start_os_process(run, ["-p", "Build it."])

    refute_received {:created, _name, _body}
  end

  test "a host running as many sandboxes as it may gives up an idle one's container for a new task's", %{
    project: project,
    run: run
  } do
    stub(Rail, :max_sandboxes, fn -> 1 end)

    issue =
      %Issue{}
      |> Issue.changeset(%{project_id: project.id, identifier: "#{project.key}-9", title: "Idle", state: :todo})
      |> Repo.insert!()

    other =
      %Task{}
      |> Task.changeset(
        %{issue_id: issue.id, stage: :engineer, worktree_name: "idle", worktree_path: "/w/idle", scratch_path: "/s/idle"},
        project.id
      )
      |> Repo.insert!()

    idle =
      Repo.insert!(%Sandbox{
        task_id: other.id,
        engine: :docker,
        image: "rail-sandbox:latest",
        volume: "rail-idle",
        status: :running,
        container_id: "c0ffee",
        started_at: DateTime.utc_now()
      })

    assert {:ok, %OsProcess{status: :running}} = Tools.start_os_process(run, ["-p", "Build it."])
    assert_received :stopped
    assert %Sandbox{status: :stopped, container_id: nil} = Repo.reload!(idle)
  end

  test "a host running as many busy sandboxes as it may keeps a new task's command waiting", %{
    project: project,
    role: role,
    run: run
  } do
    stub(Rail, :max_sandboxes, fn -> 1 end)

    issue =
      %Issue{}
      |> Issue.changeset(%{project_id: project.id, identifier: "#{project.key}-8", title: "Busy", state: :todo})
      |> Repo.insert!()

    other =
      %Task{}
      |> Task.changeset(
        %{issue_id: issue.id, stage: :engineer, worktree_name: "busy", worktree_path: "/w/busy", scratch_path: "/s/busy"},
        project.id
      )
      |> Repo.insert!()

    busy =
      Repo.insert!(%Sandbox{
        task_id: other.id,
        engine: :docker,
        image: "rail-sandbox:latest",
        volume: "rail-busy",
        status: :running,
        container_id: "b0ffee",
        started_at: DateTime.utc_now()
      })

    {:ok, other_run} =
      Pipeline.create_run(%{task_id: other.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    Repo.insert!(%OsProcess{
      run_id: other_run.id,
      task_id: other.id,
      sandbox_id: busy.id,
      stream_path: "/dev/null",
      status: :running,
      started_at: DateTime.utc_now()
    })

    assert {:ok, %OsProcess{status: :waiting_for_resources}} = Tools.start_command_process(run, :setup, "./setup.sh")
    refute_received {:created, _name, _body}
  end

  test "waits in line when Docker cannot say what the machine has free", %{run: run} do
    Req.Test.stub(Docker, &Req.Test.transport_error(&1, :econnrefused))

    assert {:ok, %OsProcess{status: :waiting_for_resources}} = Tools.start_os_process(run, ["-p", "Build it."])

    assert [
             "[rail] Turn 1 needs 2 CPUs, and Rail could not read what this machine has free. " <>
               "It is 1st in line and starts on its own as soon as enough is free."
           ] = run |> Pipeline.list_run_events() |> Enum.map(& &1.line)
  end
end
