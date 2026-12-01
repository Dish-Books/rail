defmodule Rail.Pipeline.Actions.RunPlatformCheckTest do
  use Rail.DataCase, async: true

  alias Ecto.Adapters.SQL.Sandbox
  alias Rail.Git
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @head String.duplicate("c", 40)

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "Platform Check",
        github_repo: "org/check-#{System.unique_integer([:positive])}",
        github_installation_id: 1,
        key: "RPC#{System.unique_integer([:positive])}",
        default_branch: "main",
        clone_path: "/tmp/repos/check",
        platform_settings: [
          %{
            platform: :ios,
            setup_script: "bin/setup-ios",
            ci_timeout_minutes: 20,
            reserved_cpus: 3,
            reserved_memory_gb: 5
          }
        ]
      })
      |> Repo.insert!()

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        cli: :claude,
        stage: :engineer,
        name: "engineer",
        model: "claude-opus-5-5",
        system_prompt: "You are the engineer."
      })

    issue =
      %Issue{}
      |> Issue.changeset(%{project_id: project.id, identifier: "RPC-1", title: "Check", state: :todo})
      |> Repo.insert!()

    scratch = Path.join(System.tmp_dir!(), "platform_check_#{System.unique_integer([:positive])}")
    File.mkdir_p!(scratch)
    on_exit(fn -> File.rm_rf(scratch) end)

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          branch_name: "rpc-1",
          checkout_path: "/tmp/rpc-1",
          scratch_path: scratch
        },
        project.id
      )
      |> Repo.insert!()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    check =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: task.id,
        kind: :check,
        platform: :ios,
        stream_path: Path.join(scratch, "check.log"),
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    # What the command wrote reaches the run's log as its Follower takes it from the pod, beside the engineer's own.
    _logged = Pipeline.append_run_events(run.id, nil, ["The engineer's turn."])
    _logged = Pipeline.append_run_events(run.id, check.id, ["Compiling", "BUILD SUCCEEDED"])

    stub(Git, :sync_checkout, fn _task, [fresh: true] -> :ok end)
    stub(Git, :branch_fingerprint, fn _task -> %{head_sha: @head} end)

    %{task: task, engineer: %OsProcess{run_id: run.id}, check: check}
  end

  test "runs the command in the task's pod against the engineer's commit, waits for its exit and reads its lines", %{
    task: task,
    engineer: engineer,
    check: check
  } do
    test_pid = self()

    expect(Tools, :start_command_process, fn %Run{status: :running}, :check, command, opts ->
      send(test_pid, {:started, command, opts})
      {:ok, check}
    end)

    # It exits a moment after the check starts waiting on it.
    finisher =
      spawn(fn ->
        receive do
          :go ->
            Process.sleep(200)
            check |> OsProcess.changeset(%{status: :finished, exit_code: 65}) |> Repo.update!()
        end
      end)

    Sandbox.allow(Repo, self(), finisher)
    send(finisher, :go)

    assert {:ok, %{output: "Compiling\nBUILD SUCCEEDED", exit_code: 65}} =
             Pipeline.run_platform_check(task, engineer, :ios, "xcodebuild test")

    assert_received {:started, command, opts}
    assert command =~ "./bin/setup-ios || exit $?"
    assert String.ends_with?(command, "xcodebuild test\n")
    assert opts == [platform: :ios, head_sha: @head, timeout_ms: 1_200_000, reserved_cpus: 3, reserved_memory_gb: 5]
  end

  test "a check that could not start says why", %{task: task, engineer: engineer} do
    expect(Tools, :start_command_process, fn _run, :check, "mix test", _opts -> {:error, :no_host} end)
    assert {:error, :no_host} = Pipeline.run_platform_check(task, engineer, :web, "mix test")
  end
end
