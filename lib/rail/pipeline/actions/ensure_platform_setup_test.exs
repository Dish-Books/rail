defmodule Rail.Pipeline.Actions.EnsurePlatformSetupTest do
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "Ensure Setup",
        github_repo: "org/ensure-#{System.unique_integer([:positive])}",
        github_installation_id: 1,
        key: "EPS#{System.unique_integer([:positive])}",
        default_branch: "main",
        clone_path: "/tmp/repos/ensure",
        worktree_setup_script: "bin/setup",
        platform_settings: [%{platform: :android, setup_script: "bin/setup-android"}]
      })
      |> Repo.insert!()

    issue =
      %Issue{}
      |> Issue.changeset(%{project_id: project.id, identifier: "EPS-1", title: "Setup", state: :todo})
      |> Repo.insert!()

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :review,
          worktree_name: "eps-1",
          worktree_path: "/tmp/eps-1",
          scratch_path: "/tmp/eps"
        },
        project.id
      )
      |> Repo.insert!()

    %{task: task}
  end

  test "the engineer's sandbox, and a platform with no setup script, need nothing", %{task: task} do
    reject(Tools, :run_in_sandbox, 3)
    assert :ok = Pipeline.ensure_platform_setup(task, %OsProcess{platform: :web})
    assert :ok = Pipeline.ensure_platform_setup(task, %OsProcess{platform: :ios})
  end

  test "another platform's sandbox runs its setup script once, and a failure says why", %{task: task} do
    android = %OsProcess{platform: :android}

    expect(Tools, :run_in_sandbox, fn ^android, command, [timeout_ms: 1_800_000] ->
      if command =~ "./bin/setup-android" and command =~ "/tmp/eps/.rail/setup-android",
        do: {:ok, %{exit_code: 0, output: ""}}
    end)

    assert :ok = Pipeline.ensure_platform_setup(task, android)

    expect(Tools, :run_in_sandbox, fn ^android, _command, _opts -> {:ok, %{exit_code: 2, output: "gradle: no SDK\n"}} end)

    assert {:refused, "Android's setup script exited with 2, so the app cannot run:\ngradle: no SDK\n"} =
             Pipeline.ensure_platform_setup(task, android)

    expect(Tools, :run_in_sandbox, fn ^android, _command, _opts -> {:error, :not_running} end)
    assert {:error, :not_running} = Pipeline.ensure_platform_setup(task, android)
  end
end
