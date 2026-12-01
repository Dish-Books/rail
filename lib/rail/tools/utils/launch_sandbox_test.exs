defmodule Rail.Tools.Utils.LaunchSandboxTest do
  # What a command takes into its task's pod. The pod is the suite's pretend one (`Rail.DataCase.stub_agent_spawn/1`):
  # how a pod is made is `Rail.Tools.Utils.StartSandboxTest`'s.
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess

  setup do
    # A role's prompt is read from the project's clone, which here is a plain folder rather than a repository.
    stub(Rail.Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    # An engineer turn that ends asks git whether it left uncommitted work; the checkout here is a plain directory.
    stub(Rail.Git, :checkout_dirty?, fn _checkout_path -> false end)

    tmp_dir = Path.join(System.tmp_dir!(), "launch_sandbox_#{System.unique_integer([:positive])}")
    clone_path = Path.join(tmp_dir, "clone")
    checkout_path = Path.join(tmp_dir, "launch-1/repo")
    scratch_path = Path.join(tmp_dir, "scratch")
    Enum.each([clone_path, scratch_path], &File.mkdir_p!/1)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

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
      |> Issue.changeset(%{project_id: project.id, identifier: "#{key}-1", title: "Launch Issue", state: :todo})
      |> Repo.insert!()

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          branch_name: "launch-1",
          checkout_path: checkout_path,
          scratch_path: scratch_path
        },
        project.id
      )
      |> Repo.insert!()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :starting, started_at: DateTime.utc_now()})

    %{backend: backend, checkout_path: checkout_path, project: project, role: role, run: run, scratch_path: scratch_path}
  end

  test "runs the turn in its task's sandbox, from the launch its row keeps until the runner starts it", %{
    run: run,
    checkout_path: checkout_path
  } do
    assert {:ok, %OsProcess{status: :running, sandbox_id: "sbx_" <> _id, deadline_at: nil} = os_process} =
             Tools.start_os_process(run, ["-p", "Build it."])

    # The prompt goes on stdin.
    assert %{
             "argv" => ["/usr/bin/true" | _args],
             "env" => env,
             "cwd" => ^checkout_path,
             "stderr" => "separate",
             "stdin" => stdin
           } = Jason.decode!(Repo.reload!(os_process).launch)

    assert Base.decode64!(stdin) =~ "Build it."
    assert %{"RAIL_MCP_TOKEN" => "" <> _token, "PATH" => "" <> _path} = env
    refute Enum.any?(["MIX_ENV", "DATABASE_URL", "SECRET_KEY_BASE"], &Map.has_key?(env, &1))
  end

  test "setup and CI run in the sandbox the task already has, their clocks started as each starts", %{run: run} do
    assert {:ok, %OsProcess{kind: :setup, sandbox_id: sandbox_id, deadline_at: %DateTime{}}} =
             Tools.start_command_process(run, :setup, "./setup.sh")

    assert {:ok, %OsProcess{kind: :ci, sandbox_id: ^sandbox_id} = ci} =
             Tools.start_command_process(run, :ci, "mix test", reserved_cpus: 1, timeout_ms: 60_000)

    assert %OsProcess{started_at: started_at, deadline_at: deadline_at} = Repo.reload!(ci)
    assert DateTime.diff(deadline_at, started_at, :millisecond) == 60_000
    assert %{"stderr" => "merge", "argv" => ["/bin/sh", "-c", _script]} = Jason.decode!(Repo.reload!(ci).launch)
  end

  test "an agent's Claude keeps no login: it reaches its account through the runner, with the checkout trusted", %{
    run: run,
    checkout_path: checkout_path
  } do
    assert {:ok, %OsProcess{kind: :agent} = os_process} = Tools.start_os_process(run, ["-p", "Build it."])

    assert %{"claude" => true, "env" => env, "files" => [config]} = Jason.decode!(Repo.reload!(os_process).launch)
    assert env["CLAUDE_CONFIG_DIR"] == "/tmp/rail-claude"
    assert env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] == "1"
    refute Map.has_key?(env, "RAIL_MCP_URL")
    assert %{"path" => "/tmp/rail-claude/.claude.json", "mode" => 0o600, "data" => data} = config

    assert %{"projects" => %{^checkout_path => %{"hasTrustDialogAccepted" => true}}} =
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
    checkout_path: checkout_path
  } do
    session_dir = Backend.session_dir(backend, checkout_path)
    File.mkdir_p!(session_dir)
    File.write!(Path.join(session_dir, "conv-1.jsonl"), ~s({"type":"user"}\n))

    {:ok, run} = Pipeline.update_run(run, %{conversation_id: "conv-1"})

    assert {:ok, %OsProcess{} = os_process} =
             Tools.start_os_process(run, ["-p", "Go on.", "--resume", "conv-1"])

    assert %{"files" => [_config, transcript]} = Jason.decode!(Repo.reload!(os_process).launch)
    assert transcript["path"] == Path.join(Backend.sandbox_session_dir(checkout_path), "conv-1.jsonl")
    assert Base.decode64!(transcript["data"]) == ~s({"type":"user"}\n)
  end

  test "a command gets no way to Claude", %{run: run} do
    assert {:ok, %OsProcess{kind: :setup} = setup} = Tools.start_command_process(run, :setup, "./setup.sh")

    assert %{"claude" => false, "files" => [], "env" => env} = Jason.decode!(Repo.reload!(setup).launch)
    refute Map.has_key?(env, "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC")
  end

  test "a CI command's BEAM runs as many schedulers as it reserves, not its role", %{run: run} do
    assert {:ok, %OsProcess{kind: :ci, reserved_cpus: 4} = ci} =
             Tools.start_command_process(run, :ci, "mix test", env: %{"ERL_FLAGS" => "+sbwt none"}, reserved_cpus: 4)

    assert %{"env" => %{"ERL_FLAGS" => "+S 4:4 +sbwt none"}} = Jason.decode!(Repo.reload!(ci).launch)
  end

  # The machine has 16 CPUs, keeps 3 back and gives the shared browser 2, so the
  # other 11 are the sandbox's to use while idle; its reservation is its weight
  # when others want them too.

  test "an agent turn joins its task's busy sandbox whatever account it is on", %{run: run} do
    assert {:ok, %OsProcess{kind: :setup, status: :running, sandbox_id: sandbox_id}} =
             Tools.start_command_process(run, :setup, "./setup.sh")

    assert {:ok, %OsProcess{kind: :agent, status: :running, sandbox_id: ^sandbox_id}} =
             Tools.start_os_process(run, ["-p", "Build it."])
  end
end
