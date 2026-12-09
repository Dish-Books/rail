defmodule Rail.Pipeline.Actions.CheckMarkReadyTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Roles

  setup %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Check Mark Ready"})

    {:ok, task} = Pipeline.create_task(issue, :finalize)
    {:ok, task} = Pipeline.update_task(task, %{pr_number: 151})
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    %{task: task}
  end

  test "a task at Finalize with a pull request, nothing running and no fix plan can be marked", %{task: task} do
    assert :ok = Pipeline.check_mark_ready(task)
  end

  test "a running Demo Presenter holds the task back, though a running curator does not", %{
    project: project,
    task: %Task{id: task_id} = task
  } do
    {:ok, curator} = Roles.get_role(project_id: project.id, stage: :curator)
    {:ok, demo} = Roles.get_role(project_id: project.id, stage: :demo)
    running = %{task_id: task_id, status: :running, started_at: DateTime.utc_now()}
    {:ok, _reading} = Pipeline.create_run(Map.put(running, :role_id, curator.id))

    assert :ok = task |> Repo.reload!() |> Pipeline.check_mark_ready()

    {:ok, recording} = Pipeline.create_run(Map.put(running, :role_id, demo.id))

    assert {:error, :stage_running} = task |> Repo.reload!() |> Pipeline.check_mark_ready()

    {:ok, _done} = Pipeline.update_run(recording, %{status: :finished, stage_outcome: :done})
    assert :ok = task |> Repo.reload!() |> Pipeline.check_mark_ready()
  end

  test "refuses for the stage first, then the pull request, then a fix plan waiting on approval", %{task: task} do
    task = Repo.preload(task, :issue)
    {:ok, reviewing} = Pipeline.update_task(task, %{stage: :review, pr_number: nil})
    assert {:error, {:invalid_stage, :review}} = Pipeline.check_mark_ready(reviewing)

    {:ok, no_pr} = Pipeline.update_task(reviewing, %{stage: :finalize})
    assert {:error, :no_pull_request} = Pipeline.check_mark_ready(no_pr)

    {:ok, with_pr} = Pipeline.update_task(no_pr, %{pr_number: 151})
    put_fix_plan(task, %{round: 1, findings: [], comments: [], plan: "p"})
    assert {:error, :fix_plan_waiting} = Pipeline.check_mark_ready(with_pr)

    put_fix_plan(task, %{round: 1, findings: [], comments: [], plan: "p", approved_at: DateTime.utc_now()})
    assert :ok = Pipeline.check_mark_ready(with_pr)
  end
end
