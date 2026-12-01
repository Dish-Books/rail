defmodule Rail.Pipeline.Utils.StartCiTest do
  use Rail.DataCase, async: true

  import Rail.Pipeline.Utils.StartCi

  alias Rail.Git
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @head String.duplicate("b", 40)
  @earlier String.duplicate("a", 40)

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "Start CI",
        github_repo: "org/start-ci-#{System.unique_integer([:positive])}",
        github_installation_id: 1,
        key: "SCI#{System.unique_integer([:positive])}",
        default_branch: "main",
        clone_path: "/tmp/repos/start-ci",
        ci_command: "mise run ci",
        ci_reserved_memory_gb: 2,
        platform_paths: [%{glob: "mobile/ios/**", platform: :ios}],
        platform_settings: [
          %{
            platform: :ios,
            setup_script: "bin/setup-ios",
            ci_command: "bin/ios-ci",
            ci_timeout_minutes: 50,
            reserved_cpus: 4,
            reserved_memory_gb: 6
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
      |> Issue.changeset(%{project_id: project.id, identifier: "SCI-1", title: "Both", state: :todo})
      |> Repo.insert!()

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          worktree_name: "sci-1",
          worktree_path: "/tmp/sci-1",
          scratch_path: "/tmp/sci-1-scratch",
          platforms: [:web, :ios]
        },
        project.id
      )
      |> Repo.insert!()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :finished, started_at: DateTime.utc_now()})

    stub(Git, :branch_fingerprint, fn _task -> %{head_sha: @head} end)
    stub(Git, :ci_env, fn _project, _task -> {:ok, %{"GIT_AUTHOR_NAME" => "Owner"}} end)
    test_pid = self()

    stub(Tools, :start_command_process, fn %Run{} = running, :ci, command, opts ->
      send(test_pid, {:started, opts[:platform], command, opts})
      {:ok, %OsProcess{run: running, platform: opts[:platform]}}
    end)

    %{task: task, run: Repo.preload(run, :task)}
  end

  test "each platform's CI starts at once, in its own sandbox with its own settings, setting up a sandbox not the engineer's",
       %{run: run} do
    assert {:ok, %OsProcess{platform: :web}} = start_ci(run)

    assert_received {:started, :web, "mise run ci",
                     [env: %{"GIT_AUTHOR_NAME" => "Owner"}, platform: :web, timeout_ms: 1_800_000, head_sha: @head] ++
                       _reservations}

    assert_received {:started, :ios, ios_command, ios_opts}
    assert ios_command =~ "./bin/setup-ios || exit $?"
    assert ios_command =~ "/tmp/sci-1-scratch/.rail/setup-ios"
    assert String.ends_with?(ios_command, "bin/ios-ci\n")
    assert ios_opts[:timeout_ms] == 3_000_000
    assert {ios_opts[:reserved_cpus], ios_opts[:reserved_memory_gb]} == {4, 6}
    assert Repo.get!(Run, run.id).status == :running
  end

  test "a platform that passed on an earlier commit nothing since touched is carried, unless every one is asked for",
       %{task: task, run: run} do
    %OsProcess{}
    |> OsProcess.changeset(%{
      run_id: run.id,
      task_id: task.id,
      kind: :ci,
      platform: :web,
      stream_path: "/dev/null",
      status: :finished,
      exit_code: 0,
      head_sha: @earlier,
      started_at: DateTime.utc_now()
    })
    |> Repo.insert!()

    stub(Git, :list_diff_paths, fn _task, @earlier, @head -> {:ok, ["mobile/ios/Bill.swift"]} end)

    assert {:ok, %OsProcess{platform: :ios}} = start_ci(run)
    assert_received {:started, :ios, _command, _opts}
    refute_received {:started, :web, _command, _opts}

    assert [
             %{
               line:
                 "[rail] CI on web passed on an earlier commit that this one changes nothing of theirs since, so only iOS runs."
             }
           ] =
             Pipeline.list_run_events(run)

    assert {:ok, %OsProcess{platform: :web}} = start_ci(run, all: true)
    assert_received {:started, :web, _command, _opts}
    assert_received {:started, :ios, _command, _opts}
  end

  test "a platform whose CI cannot start fails the run on why", %{run: run} do
    stub(Tools, :start_command_process, fn _run, :ci, _command, opts ->
      if opts[:platform] == :ios, do: {:error, :no_host}, else: {:ok, %OsProcess{platform: :web}}
    end)

    assert {:error, %Run{status: :finished, error: "Could not start CI: :no_host"}} = start_ci(run)
  end
end
