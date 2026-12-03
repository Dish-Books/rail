defmodule Rail.Git.Workers.FetchDefaultBranchesTest do
  use Rail.DataCase, async: true

  import ExUnit.CaptureLog

  alias Rail.Git
  alias Rail.Git.Workers.FetchDefaultBranches
  alias Rail.GitHub.Client
  alias Rail.Projects.Schemas.Project

  setup do
    Req.Test.stub(Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))
    remote = create_temp_git_repo(prefix: "rail_fetch_all_remote")
    id = System.unique_integer([:positive])

    project =
      %Project{}
      |> Project.changeset(%{
        name: "Fetch All #{id}",
        github_repo: "org/fetch-all-#{id}",
        github_installation_id: id,
        key: "FA#{id}",
        default_branch: "main"
      })
      |> Repo.insert!()

    clone = create_temp_git_repo(dir: Project.clone_path(project))
    git!(clone, ["remote", "add", "origin", remote])

    %{project: project, remote: remote, clone: clone}
  end

  test "moves an active project's origin/<default_branch> to what the remote has merged", %{
    remote: remote,
    clone: clone
  } do
    File.write!(Path.join(remote, "merged.txt"), "merged\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "a merge"])

    capture_log(fn -> assert :ok = FetchDefaultBranches.perform(%Oban.Job{args: %{}}) end)
    assert git!(clone, ["rev-parse", "origin/main"]) == git!(remote, ["rev-parse", "main"])
  end

  test "clones an active project Rail has no clone of", %{project: project, clone: clone} do
    stub(Git, :ensure_clone, &call_original(Git, :ensure_clone, [&1]))
    File.rm_rf!(clone)
    origin = create_temp_git_repo(dir: Path.join(Rail.github_git_url(), "#{project.github_repo}.git"))

    capture_log(fn -> assert :ok = FetchDefaultBranches.perform(%Oban.Job{args: %{}}) end)
    assert git!(clone, ["rev-parse", "origin/main"]) == git!(origin, ["rev-parse", "main"])
  end

  test "leaves an inactive project's clone alone", %{project: project} do
    project |> Project.changeset(%{active: false}) |> Repo.update!()

    capture_log(fn -> assert :ok = FetchDefaultBranches.perform(%Oban.Job{args: %{}}) end)
    assert {:error, _output} = Git.read_default_branch_file(project, "tracked.txt")
  end

  test "stays :ok and names the project when a fetch fails, so the rest still run", %{
    project: project,
    clone: clone
  } do
    git!(clone, ["remote", "set-url", "origin", "/tmp/nowhere_#{System.unique_integer([:positive])}"])

    assert capture_log(fn -> assert :ok = FetchDefaultBranches.perform(%Oban.Job{args: %{}}) end) =~ project.name
  end
end
