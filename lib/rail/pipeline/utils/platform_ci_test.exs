defmodule Rail.Pipeline.Utils.PlatformCiTest do
  use Rail.DataCase, async: true

  import Rail.Pipeline.Utils.CiPlatforms
  import Rail.Pipeline.Utils.PassingCi
  import Rail.Pipeline.Utils.PathPlatforms
  import Rail.Pipeline.Utils.PlatformCi
  import Rail.Pipeline.Utils.PlatformName

  alias Rail.Git
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools.Schemas.OsProcess

  @head String.duplicate("b", 40)
  @earlier String.duplicate("a", 40)

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "Platform CI",
        github_repo: "org/platform-ci-#{System.unique_integer([:positive])}",
        github_installation_id: 1,
        key: "PCI#{System.unique_integer([:positive])}",
        default_branch: "main",
        clone_path: "/tmp/repos/platform-ci",
        ci_command: "mise run ci",
        platform_paths: [%{glob: "mobile/ios/**", platform: :ios}, %{glob: "mobile/android/**", platform: :android}],
        platform_settings: [
          %{platform: :ios, ci_command: "bin/ios-ci", reserved_cpus: 4},
          %{platform: :android, ci_command: " "}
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
      |> Issue.changeset(%{project_id: project.id, identifier: "PCI-1", title: "Both apps", state: :todo})
      |> Repo.insert!()

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          worktree_name: "pci-1",
          worktree_path: "/tmp/pci-1",
          scratch_path: "/tmp/pci-1-scratch",
          platforms: [:android, :ios, :web]
        },
        project.id
      )
      |> Repo.insert!()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    ci = fn platform, attrs ->
      %OsProcess{}
      |> OsProcess.changeset(
        Map.merge(
          %{
            run_id: run.id,
            task_id: task.id,
            kind: :ci,
            platform: platform,
            stream_path: "/dev/null",
            status: :finished,
            started_at: DateTime.utc_now()
          },
          attrs
        )
      )
      |> Repo.insert!()
    end

    %{project: project, task: task, ci: ci}
  end

  test "only the platforms with a CI command run CI, web first", %{task: task} do
    assert [%{platform: :web, ci_command: "mise run ci"}, %{platform: :ios, reserved_cpus: 4}] = ci_platforms(task)
  end

  test "each path is its first matching rule's, and web's when none matches", %{project: project} do
    assert path_platforms(project, ["mobile/android/App.kt", "lib/a.ex", "mobile/ios/A.swift"]) == [:web, :ios, :android]
    assert path_platforms(project, []) == []
    assert Enum.map([:web, :ios, :android], &platform_name/1) == ["web", "iOS", "Android"]
  end

  test "a platform with no run is pending, a live one running, and a failure failed", %{task: task, ci: ci} do
    assert [%{platform: :web, state: :pending}, %{platform: :ios, state: :pending}] = platform_ci(task, @head)

    ci.(:web, %{status: :running, head_sha: @head})
    ci.(:ios, %{exit_code: 2, head_sha: @head})

    assert [%{platform: :web, state: :running}, %{platform: :ios, state: :failed}] = platform_ci(task, @head)
  end

  test "a pass on an earlier commit counts only while nothing since touched the platform", %{task: task, ci: ci} do
    ci.(:web, %{exit_code: 0, head_sha: @earlier})
    ci.(:ios, %{exit_code: 0, head_sha: @earlier})
    expect(Git, :list_diff_paths, 2, fn _task, @earlier, @head -> {:ok, ["mobile/ios/Bill.swift"]} end)

    assert [%{platform: :web, state: :passed}, %{platform: :ios, state: :pending}] = platform_ci(task, @head)

    expect(Git, :list_diff_paths, 2, fn _task, @earlier, @head -> {:error, :unreadable} end)
    assert [%{state: :pending}, %{state: :pending}] = platform_ci(task, @head)
  end

  test "a pass with no commit recorded vouches for nothing, and a run just settled stands in for its row", %{
    task: task,
    ci: ci
  } do
    web = ci.(:web, %{exit_code: 0})
    %OsProcess{id: ios_id} = ios = ci.(:ios, %{status: :running, head_sha: @head})

    assert [%{platform: :web, state: :pending}, %{platform: :ios, state: :passed, os_process: %{id: ^ios_id}}] =
             platform_ci(task, @head, [%{ios | status: :finished, exit_code: 0}])

    assert web.exit_code == 0

    # A settled run's platform counts even when the project no longer runs CI on it.
    android = %OsProcess{kind: :ci, platform: :android, status: :finished, exit_code: 1, head_sha: @head}
    assert [_web, _ios, %{platform: :android, state: :failed}] = platform_ci(task, @head, [android])
  end

  test "passing CI is the pass on HEAD, the engineer's platform's first, or HEAD itself when every pass carried over",
       %{task: task, ci: ci} do
    stub(Git, :branch_fingerprint, fn _task -> %{head_sha: @head} end)
    assert passing_ci(task) == nil

    ci.(:web, %{exit_code: 0, head_sha: @earlier})
    %OsProcess{id: ios_id} = ci.(:ios, %{exit_code: 0, head_sha: @head})
    stub(Git, :list_diff_paths, fn _task, @earlier, @head -> {:ok, ["mobile/ios/Bill.swift"]} end)
    {:ok, task} = Pipeline.update_task(task, %{sandbox_platform: :ios})

    assert %OsProcess{id: ^ios_id} = passing_ci(task)

    {:ok, task} = Pipeline.update_task(task, %{platforms: [:web]})
    assert passing_ci(task) == @head

    stub(Git, :branch_fingerprint, fn _task -> nil end)
    assert passing_ci(task) == nil
  end
end
