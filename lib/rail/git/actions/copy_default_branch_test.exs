defmodule Rail.Git.Actions.CopyDefaultBranchTest do
  use Rail.DataCase, async: true

  alias Rail.Git

  setup do
    %{remote: remote, clone: clone} = context = create_task_checkout()
    File.write!(Path.join(remote, "later.txt"), "merged later\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "Merged after the task started"])
    git!(clone, ["fetch", "--quiet", "origin"])
    context
  end

  test "brings a task's repository up to the default branch its project's clone last fetched, leaving its checkout to the sandbox",
       %{project: project, remote: remote, task: task, repo: repo, checkout: checkout} do
    latest = git!(remote, ["rev-parse", "main"])
    before = git!(checkout, ["rev-parse", "origin/main"])

    assert :ok = Git.copy_default_branch(project, task)
    assert git!(repo, ["rev-parse", "refs/remotes/origin/main"]) == latest
    assert git!(checkout, ["rev-parse", "origin/main"]) == before
    # The repository holds no branch but the task's, so the default is only origin's there.
    assert {_none, 128} = Rail.Tools.run("git", ["rev-parse", "--verify", "refs/heads/main"], cd: repo)
  end

  test "says what git said when the project's clone has not fetched the default branch, or the copy cannot be written", %{
    project: project,
    task: task,
    repo: repo
  } do
    assert {:error, output} = Git.copy_default_branch(%{project | default_branch: "develop"}, task)
    assert output =~ "couldn't find remote ref refs/remotes/origin/develop"

    # A ref git cannot lock in the repository fails the copy.
    File.mkdir_p!(Path.join(repo, "refs/remotes/origin"))
    File.write!(Path.join(repo, "refs/remotes/origin/main.lock"), "")
    assert {:error, output} = Git.copy_default_branch(project, task)
    assert output =~ "main.lock"
  end
end
