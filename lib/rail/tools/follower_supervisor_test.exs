defmodule Rail.Tools.FollowerSupervisorTest do
  use Rail.DataCase, async: true

  import Rail.Tools.Utils.GetFollowerPid

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools.FollowerSupervisor
  alias Rail.Tools.Schemas.OsProcess

  @moduletag :real_spawn

  setup do
    tmp_dir = Path.join(System.tmp_dir!(), "supervisor_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)

    project =
      %Project{}
      |> Project.changeset(%{
        name: "Supervisor Project",
        github_repo: "org/supervisor-#{System.unique_integer([:positive])}",
        github_installation_id: System.unique_integer([:positive]),
        key: "SUP",
        default_branch: "main",
        clone_path: Path.join(tmp_dir, "clone")
      })
      |> Repo.insert!()

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        cli: :claude,
        stage: :engineer,
        name: "supervisor role",
        model: "claude-opus-5-5",
        system_prompt: "You are the engineer."
      })

    run =
      %Run{}
      |> Run.changeset(%{
        task_id: UXID.generate!(prefix: "tsk"),
        role_id: role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()
      |> Repo.preload(:role)

    stream_path = Path.join(tmp_dir, "sup_test.ndjson")
    File.write!(stream_path, "")

    os_process =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: stream_path,
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    on_exit(fn ->
      File.rm_rf(tmp_dir)
    end)

    %{run: run, os_process: os_process}
  end

  test "starts and stops follower children under supervision", %{run: run, os_process: os_process} do
    {:ok, follower_pid} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 60_000)

    assert Process.alive?(follower_pid)
    assert get_follower_pid(os_process.id) == follower_pid

    assert {:ok, ^follower_pid} = FollowerSupervisor.start_follower(%{os_process | run: run})

    ref = Process.monitor(follower_pid)
    assert FollowerSupervisor.stop_follower(follower_pid) == :ok
    assert_receive {:DOWN, ^ref, :process, ^follower_pid, _reason}
    eventually(fn -> assert get_follower_pid(os_process.id) == nil end)
  end
end
