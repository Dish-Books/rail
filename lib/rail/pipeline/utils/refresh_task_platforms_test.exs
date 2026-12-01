defmodule Rail.Pipeline.Utils.RefreshTaskPlatformsTest do
  use Rail.DataCase, async: true

  import Rail.Pipeline.Utils.RefreshTaskPlatforms
  import Rail.Pipeline.Utils.StartRoleRun

  alias Rail.Git
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools.Schemas.OsProcess

  setup do
    # The plan's cards name lib/ and priv/ files, so a rule for lib/rail_web makes it reach iOS.
    project =
      %Project{}
      |> Project.changeset(%{
        name: "Refresh Platforms",
        github_repo: "org/refresh-#{System.unique_integer([:positive])}",
        github_installation_id: 1,
        key: "RTP#{System.unique_integer([:positive])}",
        default_branch: "main",
        clone_path: "/tmp/repos/refresh",
        platform_paths: [%{glob: "lib/rail_web/**", platform: :ios}, %{glob: "mobile/android/**", platform: :android}]
      })
      |> Repo.insert!()

    issue =
      %Issue{}
      |> Issue.changeset(%{project_id: project.id, identifier: "RTP-1", title: "Both", state: :todo})
      |> Repo.insert!()

    scratch = Path.join(System.tmp_dir!(), "refresh_#{System.unique_integer([:positive])}")
    worktree = Path.join(scratch, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    on_exit(fn -> File.rm_rf(scratch) end)

    task =
      %Task{}
      |> Task.changeset(
        %{issue_id: issue.id, stage: :engineer, worktree_name: "rtp-1", worktree_path: worktree, scratch_path: scratch},
        project.id
      )
      |> Repo.insert!()

    %{project: project, task: task}
  end

  test "a task with no plan, diff or added platform is web's, and stays as it is", %{task: task} do
    stub(Git, :list_diff_paths, fn _task, :base -> {:error, :unreadable} end)
    assert %Task{platforms: [:web], planned_platforms: []} = refresh_task_platforms(task)
  end

  test "the plan's cards, the diff and what a person added each add their platforms", %{task: task} do
    Repo.insert!(%Round{task_id: task.id, number: 1, plan: sheet_plan()})
    Repo.insert!(%Round{task_id: task.id, number: 2})
    stub(Git, :list_diff_paths, fn _task, :base -> {:ok, ["mobile/android/Bill.kt"]} end)

    assert %Task{planned_platforms: [:web, :ios], platforms: [:web, :ios, :android]} = refresh_task_platforms(task)

    stub(Git, :list_diff_paths, fn _task, :base -> {:ok, []} end)
    {:ok, added} = Pipeline.add_task_platform(system_scope(), task, :android)
    assert %Task{added_platforms: [:android], platforms: [:web, :ios, :android]} = added
  end

  test "a person adds a platform only to a task they can open" do
    assert {:error, :not_found} = Pipeline.add_task_platform(system_scope(), %Task{id: "tsk_gone"}, :ios)
  end

  test "an engineer whose task reaches iOS works on the Mac, in a sandbox the worktree's setup has not run in", %{
    project: project,
    task: task
  } do
    Repo.insert!(%Round{task_id: task.id, number: 1, plan: sheet_plan()})
    {:ok, task} = Pipeline.update_task(task, %{worktree_setup_at: DateTime.utc_now()})
    stub(Git, :get_or_create_worktree, fn _project, task -> {:ok, task.worktree_path} end)
    stub(Git, :branch_fingerprint, fn _task -> %{head_sha: String.duplicate("a", 40), dirty_digest: "clean"} end)
    stub(Git, :list_diff_paths, fn _task, :base -> {:ok, []} end)
    stub(Pipeline, :start_engineer_run, fn %Run{} = run -> {:ok, %OsProcess{run: run}} end)

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        cli: :claude,
        stage: :engineer,
        name: "engineer",
        model: "claude-opus-5-5",
        system_prompt: "You are the engineer."
      })

    assert {:ok, %Run{}} = start_role_run(task, role)
    assert %Task{sandbox_platform: :ios, worktree_setup_at: nil} = Repo.reload!(task)

    # Placed once, it stays where it is.
    assert {:ok, %Run{}} = start_role_run(Repo.reload!(task), role)
    assert %Task{sandbox_platform: :ios} = Repo.reload!(task)
  end
end
