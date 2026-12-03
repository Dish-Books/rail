defmodule Rail.Git.Actions.FetchDefaultBranchTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.GitHub.Client
  alias Rail.Projects.Schemas.Project

  setup do
    remote = create_temp_git_repo(prefix: "rail_fetch_remote")

    project = %Project{
      id: "prj_fetch_#{System.unique_integer([:positive])}",
      github_installation_id: 47_061,
      default_branch: "main"
    }

    repo = create_temp_git_repo(dir: Project.clone_path(project))
    git!(repo, ["remote", "add", "origin", remote])

    %{project: project, remote: remote, repo: repo}
  end

  test "fetches the default branch with a token minted for the project, and the local branch follows it", %{
    project: project,
    remote: remote,
    repo: repo
  } do
    Req.Test.expect(Client, fn conn ->
      assert conn.request_path == "/app/installations/47061/access_tokens"
      Req.Test.json(conn, %{"token" => "ghs_token"})
    end)

    assert :ok = Git.fetch_default_branch(project, :clone)
    assert git!(repo, ["rev-parse", "origin/main"]) == git!(remote, ["rev-parse", "main"])
    assert git!(repo, ["rev-parse", "main"]) == git!(remote, ["rev-parse", "main"])
    assert git!(repo, ["branch", "--show-current"]) == ""
  end

  test "fetches into the project's clone and copies what it fetched into the task's repository", %{
    project: project,
    remote: remote,
    repo: repo
  } do
    Req.Test.expect(Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))
    checkout = Path.join(System.tmp_dir!(), "rail_fetch_task_#{System.unique_integer([:positive])}")
    task = %Rail.Pipeline.Schemas.Task{checkout_path: checkout}
    git!(System.tmp_dir!(), ["init", "--quiet", "--bare", Rail.Pipeline.Schemas.Task.repo_path(task)])
    on_exit(fn -> File.rm_rf(Rail.Pipeline.Schemas.Task.repo_path(task)) end)

    assert :ok = Git.fetch_default_branch(project, task)
    assert git!(repo, ["rev-parse", "origin/main"]) == git!(remote, ["rev-parse", "main"])

    assert git!(Rail.Pipeline.Schemas.Task.repo_path(task), ["rev-parse", "refs/remotes/origin/main"]) ==
             git!(remote, ["rev-parse", "main"])
  end

  test "leaves a default branch a person checked out in another checkout of the clone where it was", %{
    project: project,
    remote: remote,
    repo: repo
  } do
    Req.Test.expect(Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))
    local_main = git!(repo, ["rev-parse", "main"])
    git!(repo, ["checkout", "--quiet", "--detach"])
    git!(repo, ["worktree", "add", Path.join(repo, ".worktrees/person"), "main"])

    assert :ok = Git.fetch_default_branch(project, :clone)
    assert git!(repo, ["rev-parse", "origin/main"]) == git!(remote, ["rev-parse", "main"])
    assert git!(repo, ["rev-parse", "main"]) == local_main
  end

  test "says what git said when the fetch fails", %{project: project, repo: repo} do
    Req.Test.expect(Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))
    git!(repo, ["remote", "set-url", "origin", "/tmp/nowhere_#{System.unique_integer([:positive])}"])

    assert {:error, output} = Git.fetch_default_branch(project, :clone)
    assert output =~ "does not appear to be a git repository"
  end

  test "says so when GitHub will not mint a token", %{project: project} do
    Req.Test.expect(Client, &(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})))

    assert {:error, {:github_api_error, 404, _body}} = Git.fetch_default_branch(project, :clone)
  end
end
