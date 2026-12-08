defmodule Rail.Tools.Actions.ReleaseMacTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Release", description: "Mac"})
    {:ok, task} = Pipeline.create_task(issue, :engineer)

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    os_process =
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: task.id,
        kind: :check,
        platform: :ios,
        stream_path: "/dev/null",
        status: :running,
        started_at: DateTime.utc_now()
      })

    {host, _token} = mac_host()
    connect_host(host.id, self(), %{"create" => {:ok, %{"user" => "rail-task"}}})
    %{os_process: os_process, task: task}
  end

  test "ends the grants a process took, and stops the task's processes on the Mac, keeping its user", %{
    os_process: os_process,
    task: %{id: task_id}
  } do
    {:ok, grant, _files} = Tools.grant_mac(os_process)

    assert :ok = Tools.release_mac(os_process)
    assert %MacGrant{released_at: %DateTime{}} = Repo.reload!(grant)
    assert_receive {:host_got, {:tell, "stop", %{sandbox: ^task_id, grace_ms: 5_000}}}
    refute MacGrant.live?(Repo.reload!(grant))
  end

  test "passes the grant to the task's other process still on the Mac, stopping nothing there", %{
    os_process: %OsProcess{id: os_process_id} = os_process,
    task: %{id: task_id}
  } do
    android =
      Repo.insert!(%{os_process | id: nil, kind: :ci, platform: :android, started_at: DateTime.utc_now()})

    {:ok, grant, _files} = Tools.grant_mac(os_process)
    {:ok, %MacGrant{id: grant_id}, _files} = Tools.grant_mac(android)
    assert grant_id == grant.id

    finished = Repo.update!(OsProcess.changeset(android, %{status: :finished, exit_code: 0}))
    assert :ok = Tools.release_mac(finished)

    assert %MacGrant{os_process_id: ^os_process_id, released_at: nil} = Repo.reload!(grant)
    refute_receive {:host_got, {:tell, "stop", _params}}, 50

    web = Repo.insert!(%{os_process | id: nil, kind: :ci, platform: :web, started_at: DateTime.utc_now()})
    assert web.task_id == task_id
    assert :ok = Tools.release_mac(Repo.update!(OsProcess.changeset(os_process, %{status: :finished, exit_code: 0})))
    assert %MacGrant{released_at: %DateTime{}} = Repo.reload!(grant)
    assert_receive {:host_got, {:tell, "stop", %{sandbox: ^task_id}}}
  end

  test "is nothing for a process that took no Mac", %{os_process: os_process} do
    assert :ok = Tools.release_mac(os_process)
    refute_receive {:host_got, _message}, 50
  end
end
