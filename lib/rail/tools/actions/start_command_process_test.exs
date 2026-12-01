defmodule Rail.Tools.Actions.StartCommandProcessTest do
  # What a command asks its task's pod to run. The pod is the suite's pretend one (`Rail.DataCase.stub_agent_spawn/1`).
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup do
    tmp_dir = Path.join(System.tmp_dir!(), "start_command_test_#{System.unique_integer([:positive])}")
    checkout_path = Path.join(tmp_dir, "checkout")
    File.mkdir_p!(checkout_path)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    project =
      %Project{}
      |> Project.changeset(%{
        name: "Command Project",
        github_repo: "org/command-#{System.unique_integer([:positive])}",
        github_installation_id: System.unique_integer([:positive]),
        key: "CMD",
        default_branch: "main",
        clone_path: Path.join(tmp_dir, "clone")
      })
      |> Repo.insert!()

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        cli: :claude,
        stage: :engineer,
        name: "engineer role",
        model: "claude-opus-5-5",
        system_prompt: "You are the engineer."
      })

    issue =
      %Issue{}
      |> Issue.changeset(%{
        project_id: project.id,
        identifier: "CMD-1",
        title: "Command Issue",
        state: :todo
      })
      |> Repo.insert!()

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          branch_name: "cmd-1",
          checkout_path: checkout_path,
          scratch_path: Path.join(tmp_dir, "scratch")
        },
        project.id
      )
      |> Repo.insert!()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    %{run: run, checkout_path: checkout_path, clone_path: project.clone_path}
  end

  test "runs the command through a shell in the checkout, which writes how it exited where Rail reads it", %{
    run: run,
    checkout_path: checkout_path
  } do
    assert {:ok, %OsProcess{kind: :setup, status: :running, command: "./setup.sh"} = os_process} =
             Tools.start_command_process(run, :setup, "./setup.sh", env: %{"FOO" => "bar"})

    exit_path = OsProcess.exit_path(os_process)
    script = "(\n./setup.sh\n)\nstatus=$?\necho $status > \"$__RAIL_EXIT_PATH\"\nexit $status\n"

    assert %{
             "argv" => ["/bin/sh", "-c", ^script],
             "cwd" => ^checkout_path,
             "env" => %{"FOO" => "bar", "__RAIL_EXIT_PATH" => ^exit_path},
             "stderr" => "merge"
           } = Jason.decode!(Repo.reload!(os_process).launch)

    assert {:ok, ""} = File.read(os_process.stream_path)
  end

  test "is given a deadline as far off as its timeout, and the commit it runs against", %{run: run} do
    assert {:ok, %OsProcess{kind: :ci, head_sha: "abc123", started_at: started_at, deadline_at: deadline_at}} =
             Tools.start_command_process(run, :ci, "mix test", timeout_ms: 90_000, head_sha: "abc123")

    assert DateTime.diff(deadline_at, started_at, :millisecond) == 90_000
  end

  test "asks for what the run's role reserves, unless its caller says otherwise", %{run: run} do
    assert {:ok, %OsProcess{reserved_cpus: 1, reserved_memory_gb: 4}} =
             Tools.start_command_process(run, :setup, "./setup.sh")

    assert {:ok, %OsProcess{reserved_cpus: 3, reserved_memory_gb: 12}} =
             Tools.start_command_process(run, :ci, "mix test", reserved_cpus: 3, reserved_memory_gb: 12)
  end

  test "an iOS command copies the checkout to the task's user on the Mac and runs there, with iOS's env", %{
    run: run,
    checkout_path: checkout_path
  } do
    project = Repo.preload(run, task: :project).task.project
    env = %{"DEVELOPER_DIR" => "/Applications/Xcode.app", "NOTE" => "it's"}

    {:ok, _project} =
      Projects.update_project(system_scope(), project, %{platform_settings: [%{platform: :ios, env: env}]})

    # No Mac is free, so it waits, its launch kept.
    assert {:ok, %OsProcess{platform: :ios, status: :waiting_for_resources} = os_process} =
             Tools.start_command_process(run, :ci, "xcodebuild test", platform: :ios)

    assert %{"executable" => "/bin/sh", "args" => ["-c", script]} = Jason.decode!(Repo.reload!(os_process).launch)

    assert script =~
             "rsync -a --delete --filter=':- .gitignore' -e 'ssh -F /tmp/rail-mac/config mac' ./ mac:'#{checkout_path}/' || exit $?\n"

    assert script =~ "ssh -F /tmp/rail-mac/config mac 'sh -s' <<'RAIL_MAC'\n"
    assert script =~ "export DEVELOPER_DIR='/Applications/Xcode.app'\n"
    assert script =~ "export NOTE='it'\\''s'\n"
    assert script =~ "cd '#{checkout_path}' || exit 1\nxcodebuild test\nRAIL_MAC\n"
  end

  test "an Android command runs on the Mac too, and a web one in the pod", %{run: run} do
    assert {:ok, %OsProcess{status: :waiting_for_resources} = android} =
             Tools.start_command_process(run, :ci, "gradle test", platform: :android)

    assert %{"args" => ["-c", "(\nrsync -a --delete " <> _rest]} = Jason.decode!(Repo.reload!(android).launch)

    assert {:ok, %OsProcess{status: :running} = web} = Tools.start_command_process(run, :ci, "mix test", platform: :web)
    assert %{"argv" => ["/bin/sh", "-c", "(\nmix test\n)" <> _rest]} = Jason.decode!(Repo.reload!(web).launch)
  end

  # Plan's setup runs beside its agent, so its place in the line is its own and the run stays the agent's.
  describe "a setup beside Plan's agent" do
    setup %{run: run} do
      task = Repo.get!(Task, run.task_id)

      {:ok, plan} =
        Roles.create_role(system_scope(), Repo.get!(Project, task.project_id), %{
          cli: :claude,
          stage: :plan,
          name: "plan role",
          model: "claude-opus-5-5",
          system_prompt: "You are the planner."
        })

      %{plan: plan, task: task}
    end

    test "that starts at once leaves the run waiting for its agent's turn", %{plan: plan, task: task} do
      {:ok, plan_run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: plan.id,
          status: :waiting_for_resources,
          started_at: DateTime.utc_now()
        })

      assert {:ok, %OsProcess{kind: :setup, status: :running}} = Tools.start_command_process(plan_run, :setup, "true")
      assert {:ok, %{status: :waiting_for_resources}} = Pipeline.get_run(plan_run.id)
    end

    test "that waits for a Mac leaves a run whose turn is over as it was", %{plan: plan, task: task} do
      {:ok, plan_run} =
        Pipeline.create_run(%{task_id: task.id, role_id: plan.id, status: :finished, started_at: DateTime.utc_now()})

      assert {:ok, %OsProcess{kind: :setup, status: :waiting_for_resources}} =
               Tools.start_command_process(plan_run, :setup, "./setup", platform: :ios)

      assert {:ok, %{status: :finished}} = Pipeline.get_run(plan_run.id)
    end
  end
end
