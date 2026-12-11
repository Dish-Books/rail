defmodule Rail.Pipeline.Utils.CiRunFinishedTest do
  use Rail.DataCase, async: true

  import Rail.Pipeline.Utils.CiRunFinished

  alias Rail.Git
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  @head String.duplicate("b", 40)

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "CI Finished",
        github_repo: "org/ci-finished-#{System.unique_integer([:positive])}",
        github_installation_id: 1,
        key: "CIF#{System.unique_integer([:positive])}",
        default_branch: "main",
        ci_command: "mise run ci",
        platform_settings: [%{platform: :ios, ci_command: "bin/ios-ci"}]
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
      %Issue{origin: :form}
      |> Issue.changeset(%{project_id: project.id, identifier: "CIF-1", title: "Both", state: :todo})
      |> Repo.insert!()

    scratch = Path.join(System.tmp_dir!(), "ci_finished_#{System.unique_integer([:positive])}")
    File.mkdir_p!(scratch)
    on_exit(fn -> File.rm_rf(scratch) end)

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          branch_name: "cif-1",
          checkout_path: Path.join(scratch, "worktree"),
          scratch_path: scratch,
          platforms: [:web, :ios]
        },
        project.id
      )
      |> Repo.insert!()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :finished, started_at: DateTime.utc_now()})

    ci = fn platform, attrs ->
      os_process =
        %OsProcess{}
        |> OsProcess.changeset(
          Map.merge(
            %{
              run_id: run.id,
              task_id: task.id,
              kind: :ci,
              platform: platform,
              command: "#{platform} ci",
              stream_path: Path.join(scratch, "#{platform}.log"),
              status: :finished,
              head_sha: @head,
              started_at: DateTime.utc_now()
            },
            attrs
          )
        )
        |> Repo.insert!()

      _logged = Pipeline.append_run_events(run.id, os_process.id, ["#{platform} said why"])
      os_process
    end

    settled = fn exit_code -> %{Repo.get!(Run, run.id) | exit_code: exit_code, task: Repo.reload!(task), role: role} end

    stub(Git, :branch_fingerprint, fn _task -> %{head_sha: @head} end)
    %{task: task, ci: ci, settled: settled}
  end

  test "a platform still running holds the run open, pushing nothing", %{ci: ci, settled: settled} do
    web = ci.(:web, %{exit_code: 0})
    ci.(:ios, %{status: :running})
    reject(Git, :push_branch, 3)

    assert %Run{status: :running, exit_code: nil, error: nil} = ci_run_finished(settled.(0), web)
  end

  test "a platform stopped part way sends nothing back", %{ci: ci, settled: settled} do
    ci.(:web, %{exit_code: 0})
    ios = ci.(:ios, %{exit_code: -1})
    reject(Pipeline, :start_engineer_run, 1)

    assert %Run{exit_code: -1, error: "CI was stopped before it finished. Run it again from the diff when ready."} =
             ci_run_finished(settled.(-1), ios)
  end

  test "a platform whose sandbox went away part way runs its CI again on the same commit", %{
    task: task,
    ci: ci,
    settled: settled
  } do
    sandbox =
      Repo.insert!(%Sandbox{
        task_id: task.id,
        image: "registry.test/app:1",
        volume: "rail-cif-1",
        status: :stopped,
        note: "Its pod was gone."
      })

    ci.(:web, %{exit_code: 0})
    ios = ci.(:ios, %{exit_code: -1, ended_reason: :finished, sandbox_id: sandbox.id})
    stub(Git, :ci_env, fn _project, _task -> {:ok, %{}} end)
    reject(Pipeline, :start_engineer_run, 1)
    test_pid = self()

    expect(Tools, :start_command_process, fn %Run{} = running, :ci, "bin/ios-ci", opts ->
      send(test_pid, {:started, opts[:platform], opts[:head_sha]})
      {:ok, %OsProcess{run: running}}
    end)

    assert %Run{status: :running, exit_code: nil, error: nil} = ci_run_finished(settled.(-1), ios)
    assert_received {:started, :ios, @head}

    assert Enum.any?(
             Pipeline.list_run_events(%Run{id: ios.run_id}),
             &(&1.line =~ "iOS's CI lost its sandbox before it finished, so CI runs again. Its pod was gone.")
           )
  end

  test "a platform that lost its sandbox twice in a row is not run a third time", %{ci: ci, settled: settled} do
    ci.(:web, %{exit_code: 0})
    ci.(:ios, %{exit_code: -1, ended_reason: :finished})
    ios = ci.(:ios, %{exit_code: -1, ended_reason: :finished})
    reject(Tools, :start_command_process, 4)
    reject(Pipeline, :start_engineer_run, 1)

    assert %Run{exit_code: -1, error: "CI lost its sandbox twice in a row before it finished" <> rest} =
             ci_run_finished(settled.(-1), ios)

    assert rest =~ "Its sandbox is gone. Run it again from the diff when ready."
  end

  test "a real failure beside a lost sandbox goes back to the engineer alone", %{ci: ci, settled: settled} do
    web = ci.(:web, %{exit_code: 1})
    ci.(:ios, %{exit_code: -1, ended_reason: :finished})
    reject(Tools, :start_command_process, 4)
    test_pid = self()

    expect(Pipeline, :start_engineer_run, fn %Run{pending_answer: note} = briefed ->
      send(test_pid, {:note, note})
      {:ok, %OsProcess{run: briefed}}
    end)

    assert %Run{ci_failure_streak: 1} = ci_run_finished(settled.(1), web)
    assert_received {:note, note}
    assert note =~ "`web ci` exited with code 1."
    refute note =~ "code -1"
  end

  test "two platforms that failed both go back to the engineer, each named with the end of its log", %{
    ci: ci,
    settled: settled
  } do
    web = ci.(:web, %{exit_code: 1})
    ci.(:ios, %{exit_code: 2})
    test_pid = self()

    expect(Pipeline, :start_engineer_run, fn %Run{pending_answer: note} = briefed ->
      send(test_pid, {:note, note})
      {:ok, %OsProcess{run: briefed}}
    end)

    assert %Run{ci_failure_streak: 1} = ci_run_finished(settled.(1), web)
    assert_received {:note, note}
    assert note =~ "CI failed on the last commit: web's CI exited with code 1."
    assert note =~ "CI failed on the last commit: iOS's CI exited with code 2."
    assert note =~ "web said why"
    assert note =~ "ios said why"
  end

  test "a platform the task gained while CI ran has its CI started", %{ci: ci, settled: settled} do
    web = ci.(:web, %{exit_code: 0})
    test_pid = self()
    stub(Git, :ci_env, fn _project, _task -> {:ok, %{}} end)

    expect(Tools, :start_command_process, fn %Run{} = running, :ci, "bin/ios-ci", opts ->
      send(test_pid, {:started, opts[:platform]})
      {:ok, %OsProcess{run: running}}
    end)

    assert %Run{status: :running} = ci_run_finished(settled.(0), web)
    assert_received {:started, :ios}

    expect(Tools, :start_command_process, fn _run, :ci, _command, _opts -> {:error, :no_host} end)
    assert %Run{error: "Could not start CI: :no_host"} = ci_run_finished(settled.(0), web)
  end

  test "every platform passing pushes the commit the last of them ran on", %{task: task, ci: ci, settled: settled} do
    ci.(:web, %{exit_code: 0})
    %OsProcess{id: ios_id} = ios = ci.(:ios, %{exit_code: 0})
    {:ok, _task} = Pipeline.update_task(task, %{pr_number: 7})
    expect(Git, :push_branch, fn _scope, _task, %OsProcess{id: ^ios_id} -> :ok end)

    assert %Run{stage_outcome: :done, error: nil} = ci_run_finished(settled.(0), ios)
  end

  test "a pass while a message waits pushes, and leaves review to the turn that answers it", %{
    task: task,
    ci: ci,
    settled: settled
  } do
    ci.(:web, %{exit_code: 0})
    ios = ci.(:ios, %{exit_code: 0})
    {:ok, _task} = Pipeline.update_task(task, %{pr_number: 7})
    expect(Git, :push_branch, fn _scope, _task, _os_process -> :ok end)
    reject(&Pipeline.send_to_next_stage/1)

    waiting = %{settled.(0) | review_on_ci_pass: true, pending_chat: "Fix a couple of files too."}

    assert %Run{stage_outcome: :in_progress, review_on_ci_pass: true, error: nil} = ci_run_finished(waiting, ios)
    assert Enum.any?(Pipeline.list_run_events(waiting), &(&1.line =~ "goes to Review once the engineer"))
  end
end
