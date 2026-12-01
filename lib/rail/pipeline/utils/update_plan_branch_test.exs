defmodule Rail.Pipeline.Utils.UpdatePlanBranchTest do
  use Rail.DataCase, async: true

  import Rail.Pipeline.Utils.UpdatePlanBranch

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools.Schemas.OsProcess

  @moduletag :real_update_plan_branch

  setup %{project: project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Update Plan Branch"})
    {:ok, task} = Pipeline.create_task(issue, :plan)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    # Git is only ever asked through Rail.Git, so the worktree is a plain directory beside its repository.
    checkout_path = Path.join(task.scratch_path, "worktree")
    Enum.each([checkout_path, checkout_path <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: checkout_path})
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :plan)

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    stub(Rail, :sandbox_runtime, fn -> :docker end)

    %{run: %{run | task: task}, task: task}
  end

  test "leaves a checkout on Rail's own disk as it was", %{run: run} do
    stub(Rail, :sandbox_runtime, fn -> :local end)
    reject(&Git.fast_forward_branch/2)

    assert :ok = update_plan_branch(run)
  end

  test "fast-forwards the branch and says where it moved to", %{run: run, task: %Task{id: task_id}} do
    expect(Git, :fast_forward_branch, fn %Project{default_branch: "main"}, %Task{id: ^task_id} ->
      {:ok, %{from: String.duplicate("a", 40), to: "0123456789abcdef"}}
    end)

    assert :ok = update_plan_branch(run)

    assert [%{line: "[rail] Brought the branch up to origin/main (0123456) before this turn."}] =
             Pipeline.list_run_events(run)
  end

  test "says nothing of a branch already up to date", %{run: run} do
    expect(Git, :fast_forward_branch, fn _project, _task -> {:ok, :up_to_date} end)

    assert :ok = update_plan_branch(run)
    assert [] = Pipeline.list_run_events(run)
  end

  test "says why the branch stayed behind, on one line each, and lets the turn go on", %{run: run} do
    for result <- [{:error, :own_commits}, {:error, {:conflicts, ["a.ex", "b.ex"]}}, {:error, "fatal: no\n  repo"}] do
      expect(Git, :fast_forward_branch, fn _project, _task -> result end)
      assert :ok = update_plan_branch(run)
    end

    expect(Git, :fast_forward_branch, fn _project, _task -> {:error, :timeout} end)
    assert :ok = update_plan_branch(run)

    assert [
             %{
               line:
                 "[rail] The branch has commits of its own, so Rail left it behind origin/main rather than merge at Plan. Update merges it in once the task is at Review."
             },
             %{
               line:
                 "[rail] The branch stays behind origin/main: its uncommitted changes conflict with it in `a.ex`, `b.ex`."
             },
             %{line: "[rail] Could not bring the branch up to origin/main before this turn: fatal: no repo"},
             %{line: "[rail] Could not bring the branch up to origin/main before this turn: :timeout"}
           ] = Pipeline.list_run_events(run)
  end

  test "leaves the branch alone while the worktree setup runs in it", %{run: run, task: task} do
    Repo.insert!(%OsProcess{
      run_id: run.id,
      task_id: task.id,
      kind: :setup,
      stream_path: "/tmp/update_plan_branch/#{run.id}.log",
      status: :running,
      started_at: DateTime.utc_now()
    })

    reject(&Git.fast_forward_branch/2)

    assert :ok = update_plan_branch(run)

    assert [%{line: "[rail] The worktree setup is still running, so the branch stays where it is until the next turn."}] =
             Pipeline.list_run_events(run)
  end

  test "has nothing to move for a task whose repository is gone", %{run: run, task: task} do
    File.rm_rf!(Task.repo_path(task))
    reject(&Git.fast_forward_branch/2)

    assert :ok = update_plan_branch(run)
  end
end
