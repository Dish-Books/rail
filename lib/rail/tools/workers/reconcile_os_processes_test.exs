defmodule Rail.Tools.Workers.ReconcileOsProcessesTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Roles
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Workers.ReconcileOsProcesses

  test "settles a process whose pod went with nobody following it", %{project: project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Orphaned"})
    {:ok, task} = Pipeline.create_task(issue, :review)
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :triage)
    sandbox = Repo.insert!(%Sandbox{task_id: task.id, image: "app:1", volume: "rail-orphan", status: :stopped})

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    os_process =
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: task.id,
        sandbox_id: sandbox.id,
        stream_path: "/dev/null",
        status: :running,
        started_at: DateTime.utc_now()
      })

    Pipeline.append_run_events(run.id, os_process.id, [
      ~s({"type":"result","subtype":"success","session_id":"sess-orphan"})
    ])

    assert :ok = ReconcileOsProcesses.perform(%Oban.Job{args: %{}})

    assert %OsProcess{status: :finished, ended_reason: :finished, exit_code: 0} = Repo.reload!(os_process)
    assert {:ok, %Run{status: :finished, conversation_id: "sess-orphan"}} = Pipeline.get_run(run.id)
  end
end
