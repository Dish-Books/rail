defmodule Rail.Tools.Actions.GetWaitingProcessTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Wait", description: "Account"})
    {:ok, task} = Pipeline.create_task(issue, :engineer)

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    %{run: run}
  end

  test "is the process the run waits on, the latest queued", %{run: run} do
    now = DateTime.utc_now()

    for {status, queued_at} <- [{:waiting_for_resources, -60}, {:finished, 0}] do
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: "/dev/null",
        status: status,
        started_at: now,
        queued_at: DateTime.shift(now, second: queued_at)
      })
    end

    %OsProcess{id: latest_id} =
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: "/dev/null",
        status: :waiting_for_resources,
        started_at: now,
        queued_at: now
      })

    assert {:ok, %{os_process: %OsProcess{id: ^latest_id}}} = Tools.get_waiting_process(run)
  end

  test "is nothing for a run that waits on nothing", %{run: run} do
    Repo.insert!(%OsProcess{
      run_id: run.id,
      task_id: run.task_id,
      stream_path: "/dev/null",
      status: :running,
      started_at: DateTime.utc_now()
    })

    assert {:error, :not_waiting} = Tools.get_waiting_process(run)
  end
end
