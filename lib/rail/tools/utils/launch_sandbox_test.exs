defmodule Rail.Tools.Utils.LaunchSandboxTest do
  use Rail.DataCase, async: true

  import Rail.Tools.Utils.ReadExecFiles

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Schemas.TaskAttachment
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess

  setup do
    stub(Rail.Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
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
        default_branch: "main"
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
      %Issue{origin: :form}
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

    assert %{
             "argv" => ["claude" | _args],
             "env" => env,
             "cwd" => ^checkout_path,
             "stderr" => "separate",
             "stdin" => stdin
           } = Jason.decode!(Repo.reload!(os_process).launch)

    assert Base.decode64!(stdin) =~ "Build it."
    assert %{"RAIL_MCP_TOKEN" => "" <> _token, "MISE_AUTO_INSTALL" => "false"} = env
    refute Enum.any?(["MIX_ENV", "DATABASE_URL", "SECRET_KEY_BASE", "HOME", "PATH", "TMPDIR"], &Map.has_key?(env, &1))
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

  test "an agent turn finds what Rail wrote for it in its scratch folder, and none of what is Rail's alone, with a bucket file named in its launch and read as it is sent",
       %{
         run: run,
         scratch_path: scratch_path
       } do
    for {path, data} <- [
          {"design/plan-a.html", "the designer's own"},
          {"demo/frames/1.jpg", "Rail's alone"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(scratch_path, path)))
      File.write!(Path.join(scratch_path, path), data)
    end

    task = Repo.get!(Task, run.task_id)
    bucket = stub_bucket()
    put_design(task, [%{key: "plan-a", title: "Plan A"}])
    put_bucket_object(bucket, "tasks/#{task.id}/attachments/a.png", "image/png", "png")
    Repo.insert!(%TaskAttachment{task_id: task.id, project_id: task.project_id, name: "a.png"})

    put_report(task, :qa, "report")

    assert {:ok, %OsProcess{} = os_process} =
             Tools.start_os_process(run, ["-p", "Build it.", "--append-system-prompt", "Be brief."])

    %{"argv" => argv, "files" => files} = launch = Jason.decode!(Repo.reload!(os_process).launch)
    [system_prompt] = for {"--append-system-prompt-file", path} <- Enum.zip(argv, tl(argv)), do: path
    attachment = Path.join(scratch_path, "attachments/a.png")
    named = "tasks/#{task.id}/attachments/a.png"
    assert [%{"object" => ^named, "mode" => 0o644} = launched] = Enum.filter(files, &(&1["path"] == attachment))
    refute Map.has_key?(launched, "data")
    sent = Map.new(read_exec_files(launch)["files"], &{&1["path"], &1["bytes"]})

    assert sent[system_prompt] == "Be brief."
    assert %{"options" => [%{"key" => "plan-a"}]} = Jason.decode!(sent[Path.join(scratch_path, "design/manifest.json")])
    assert sent[Path.join(scratch_path, "reports/qa.md")] == "report\n"
    assert sent[Path.join(scratch_path, "attachments/a.png")] == "png"
    refute Map.has_key?(sent, Path.join(scratch_path, "design/plan-a.html"))
    refute Map.has_key?(sent, Path.join(scratch_path, "demo/frames/1.jpg"))
  end

  test "a design turn gets Rail's design kit in its scratch folder, named and not copied into its launch, and no other turn does",
       %{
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

    sent = Map.new(Jason.decode!(Repo.reload!(designing).launch)["files"], &{&1["path"], &1})

    assert %{"kit" => "tailwind.js", "mode" => 0o644} =
             kit_file = sent[Path.join([scratch_path, "design-kit", "tailwind.js"])]

    refute Map.has_key?(kit_file, "data")
    read = read_exec_files(Jason.decode!(Repo.reload!(designing).launch))["files"]
    assert %{"bytes" => "tw", "mode" => 0o644} = Enum.find(read, &(&1["path"] =~ "design-kit/tailwind.js"))

    assert {:ok, %OsProcess{} = building} = Tools.start_os_process(run, ["-p", "Build it."])
    refute Enum.any?(Jason.decode!(Repo.reload!(building).launch)["files"], &(&1["path"] =~ "design-kit"))
  end

  test "a turn that resumes a conversation is sent no copy of it: the conversation is on its task's disk", %{
    run: run
  } do
    {:ok, run} = Pipeline.update_run(run, %{conversation_id: "conv-1"})

    assert {:ok, %OsProcess{} = os_process} =
             Tools.start_os_process(run, ["-p", "Go on.", "--resume", "conv-1"])

    assert %{"argv" => ["claude", "-p", "--resume", "conv-1"], "files" => [%{"path" => "/tmp/rail-claude/.claude.json"}]} =
             Jason.decode!(Repo.reload!(os_process).launch)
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

  test "an agent turn joins its task's busy sandbox whatever account it is on", %{run: run} do
    assert {:ok, %OsProcess{kind: :setup, status: :running, sandbox_id: sandbox_id}} =
             Tools.start_command_process(run, :setup, "./setup.sh")

    assert {:ok, %OsProcess{kind: :agent, status: :running, sandbox_id: ^sandbox_id}} =
             Tools.start_os_process(run, ["-p", "Build it."])
  end
end
