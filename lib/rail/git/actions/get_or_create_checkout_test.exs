defmodule Rail.Git.Actions.GetOrCreateCheckoutTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.GitHub.Client
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  setup do
    Req.Test.stub(Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))
    remote = create_temp_git_repo(prefix: "rail_worktree_remote")

    project = %Project{
      id: "prj_goc_#{System.unique_integer([:positive])}",
      default_branch: "main",
      github_installation_id: 47_061
    }

    repo = create_temp_git_repo(dir: Project.clone_path(project))
    git!(repo, ["remote", "add", "origin", remote])
    tasks = Path.join([Rail.tasks_root(), "prj_get_or_create_#{System.unique_integer([:positive])}"])
    on_exit(fn -> File.rm_rf(tasks) end)

    %{
      remote: remote,
      repo: repo,
      tasks: tasks,
      project: project
    }
  end

  test "a task whose repository is there is given it as it is", %{tasks: tasks, project: project} do
    wt_path = Path.join([tasks, "feature-existing", "repo"])
    task = %Task{checkout_path: wt_path, branch_name: "feature-existing"}
    assert {:ok, ^wt_path} = Git.get_or_create_checkout(project, task)
    head = git!(Task.repo_path(task), ["rev-parse", "refs/heads/feature-existing"])
    reject(Git, :fetch_default_branch, 2)

    assert {:ok, ^wt_path} = Git.get_or_create_checkout(project, task)
    assert git!(Task.repo_path(task), ["rev-parse", "refs/heads/feature-existing"]) == head
  end

  test "makes the task a bare repository of Rail's, borrowing the project clone's objects and holding its branch", %{
    remote: remote,
    repo: repo,
    tasks: tasks,
    project: project
  } do
    wt_path = Path.join([tasks, "feature-repo", "repo"])
    task = %Task{checkout_path: wt_path, branch_name: "feature-repo"}

    assert {:ok, ^wt_path} = Git.get_or_create_checkout(project, task)

    task_repo = Task.repo_path(task)
    assert git!(task_repo, ["rev-parse", "--is-bare-repository"]) == "true\n"
    assert git!(task_repo, ["symbolic-ref", "HEAD"]) == "refs/heads/feature-repo\n"
    assert git!(task_repo, ["rev-parse", "refs/heads/feature-repo"]) == git!(remote, ["rev-parse", "main"])
    assert git!(task_repo, ["config", "remote.origin.url"]) == remote <> "\n"
    assert git!(task_repo, ["config", "core.logallrefupdates"]) == "true\n"
    assert File.read!(Path.join(task_repo, "objects/info/alternates")) =~ Path.join(repo, ".git/objects")

    assert task_repo |> File.ls!() |> Enum.reject(&(&1 in ["HEAD", "config", "objects", "refs", "logs", "packed-refs"])) ==
             []

    refute File.exists?(task_repo <> ".new")
    refute File.exists?(wt_path)
  end

  test "takes none of the project clone's hooks, and the clone knows nothing of the task's branch", %{
    repo: repo,
    tasks: tasks,
    project: project
  } do
    File.write!(Path.join(repo, ".git/hooks/pre-push"), "#!/bin/sh\nexit 0\n")
    wt_path = Path.join([tasks, "feature-own", "repo"])
    task = %Task{checkout_path: wt_path, branch_name: "feature-own"}

    assert {:ok, ^wt_path} = Git.get_or_create_checkout(project, task)

    refute File.exists?(Path.join(Task.repo_path(task), "hooks"))
    refute git!(repo, ["branch", "--list"]) =~ "feature-own"
    refute git!(repo, ["worktree", "list"]) =~ "feature-own"
  end

  test "starts a new branch at origin's latest default branch, not the clone's stale local one, tracking nothing", %{
    remote: remote,
    tasks: tasks,
    project: project
  } do
    File.write!(Path.join(remote, "upstream.txt"), "merged since the clone\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "upstream commit"])
    wt_path = Path.join([tasks, "feature-1", "repo"])
    task = %Task{id: "tsk_feature_1", checkout_path: wt_path, branch_name: "feature-1"}

    assert {:ok, ^wt_path} = Git.get_or_create_checkout(project, task)

    task_repo = Task.repo_path(task)
    assert git!(task_repo, ["rev-parse", "refs/heads/feature-1"]) == git!(remote, ["rev-parse", "main"])
    assert git!(task_repo, ["rev-parse", "refs/remotes/origin/main"]) == git!(remote, ["rev-parse", "main"])
    assert {_no_upstream, 1} = Tools.run("git", ["config", "branch.feature-1.merge"], cd: task_repo)
    refute Git.branch_unpushed?(task)
  end

  test "holds only the default branch among its remote branches, not the project clone's other branches", %{
    repo: repo,
    tasks: tasks,
    project: project
  } do
    git!(repo, ["branch", "another-task"])
    wt_path = Path.join([tasks, "feature-single", "repo"])
    task = %Task{checkout_path: wt_path, branch_name: "feature-single"}

    assert {:ok, ^wt_path} = Git.get_or_create_checkout(project, task)

    assert task
           |> Task.repo_path()
           |> git!(["for-each-ref", "--format=%(refname)", "refs/remotes"])
           |> String.split() == ["refs/remotes/origin/main"]
  end

  test "a commit the sandbox syncs onto the branch reads as the branch's own, not yet pushed", %{
    tasks: tasks,
    project: project
  } do
    wt_path = Path.join([tasks, "feature-pushed", "repo"])
    task = %Task{id: "tsk_feature_pushed", checkout_path: wt_path, branch_name: "feature-pushed"}
    assert {:ok, ^wt_path} = Git.get_or_create_checkout(project, task)
    task_repo = Task.repo_path(task)

    own = git!(task_repo, ["commit-tree", "-p", "feature-pushed", "-m", "Work in the checkout", "feature-pushed^{tree}"])
    git!(task_repo, ["update-ref", "refs/heads/feature-pushed", String.trim(own)])

    assert Git.branch_unpushed?(task)
  end

  test "a task with a pull request starts on its branch as the remote has it", %{
    remote: remote,
    tasks: tasks,
    project: project
  } do
    git!(remote, ["checkout", "--quiet", "-b", "outside/work"])
    File.write!(Path.join(remote, "work.ex"), "work\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "Work done outside Rail"])
    git!(remote, ["checkout", "--quiet", "main"])
    wt_path = Path.join([tasks, "outside/work", "repo"])
    task = %Task{checkout_path: wt_path, branch_name: "outside/work", pr_number: 7}

    assert {:ok, ^wt_path} = Git.get_or_create_checkout(project, task)

    task_repo = Task.repo_path(task)
    assert git!(task_repo, ["symbolic-ref", "HEAD"]) == "refs/heads/outside/work\n"
    assert git!(task_repo, ["rev-parse", "refs/heads/outside/work"]) == git!(remote, ["rev-parse", "outside/work"])
    assert {_no_upstream, 1} = Tools.run("git", ["config", "branch.outside/work.merge"], cd: task_repo)
  end

  test "a pull request whose branch the remote does not have leaves nothing behind", %{tasks: tasks, project: project} do
    wt_path = Path.join([tasks, "gone", "repo"])

    assert {:error, "Failed to create the task's clone at " <> reason} =
             Git.get_or_create_checkout(project, %Task{checkout_path: wt_path, branch_name: "gone", pr_number: 8})

    assert reason =~ "couldn't find remote ref"
    refute File.exists?(wt_path)
    refute File.exists?(wt_path <> ".new")
    refute File.exists?(wt_path <> ".git")
    refute File.exists?(wt_path <> ".git.new")
  end

  test "errors when origin has no such default branch", %{tasks: tasks, project: project} do
    wt_path = Path.join([tasks, "feature-missing-base", "repo"])

    assert {:error, reason} =
             Git.get_or_create_checkout(
               %{project | default_branch: "primary"},
               %Task{checkout_path: wt_path, branch_name: "feature-missing-base"}
             )

    assert reason =~ "couldn't find remote ref primary"
    refute File.dir?(wt_path)
  end

  test "passes on GitHub refusing a token as it came", %{tasks: tasks, project: project} do
    Req.Test.stub(Client, &(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})))
    wt_path = Path.join([tasks, "feature-no-token", "repo"])

    assert {:error, {:github_api_error, 404, _body}} =
             Git.get_or_create_checkout(project, %Task{checkout_path: wt_path, branch_name: "feature-no-token"})
  end

  test "says what git said when the branch cannot be created, and leaves nothing behind", %{
    tasks: tasks,
    project: project
  } do
    wt_path = Path.join([tasks, "bad-name", "repo"])

    assert {:error, reason} =
             Git.get_or_create_checkout(project, %Task{checkout_path: wt_path, branch_name: "bad..name"})

    assert reason =~ "Failed to create the task's clone at #{wt_path}"
    assert reason =~ "not a valid branch name"
    refute File.exists?(wt_path <> ".new")
  end

  test "starts from the project's non-main default branch, one the project's clone has never had", %{
    remote: remote,
    tasks: tasks,
    project: project
  } do
    git!(remote, ["branch", "develop"])
    wt_path = Path.join([tasks, "feature-from-dev", "repo"])

    assert {:ok, ^wt_path} =
             Git.get_or_create_checkout(
               %{project | default_branch: "develop"},
               %Task{checkout_path: wt_path, branch_name: "feature-from-dev"}
             )

    assert git!(wt_path <> ".git", ["rev-parse", "refs/heads/feature-from-dev"]) == git!(remote, ["rev-parse", "develop"])
  end

  test "falls back to the task id when the task has no branch name", %{tasks: tasks, project: project} do
    expected = Path.join([tasks, "tsk_by_id", "repo"])
    task = %Task{id: "tsk_by_id", checkout_path: expected}

    assert {:ok, ^expected} = Git.get_or_create_checkout(project, task)
    assert git!(Task.repo_path(task), ["symbolic-ref", "HEAD"]) == "refs/heads/tsk_by_id\n"
  end

  test "errors when the project's clone is not a repository", %{tasks: tasks, project: project} do
    project = %{project | id: "prj_not_a_repo_#{System.unique_integer([:positive])}"}
    File.mkdir_p!(Project.clone_path(project))
    on_exit(fn -> File.rm_rf(Project.clone_path(project)) end)

    wt_path = Path.join([tasks, "fail", "repo"])

    assert {:error, reason} =
             Git.get_or_create_checkout(project, %Task{checkout_path: wt_path, branch_name: "fail-branch"})

    assert reason =~ "not a git repository"
  end

  test "a task whose repository Rail's disk lost gets it again, on the branch as Rail last pushed it" do
    %{project: project, task: task, repo: repo, checkout: checkout} = create_task_checkout()
    git!(checkout, ["commit", "--allow-empty", "-m", "pushed work"])
    pushed = String.trim(git!(checkout, ["rev-parse", "HEAD"]))
    assert :ok = Git.push_branch(system_scope(), task, pushed)
    git!(checkout, ["commit", "--allow-empty", "-m", "unpushed work"])
    File.rm_rf!(repo)

    assert {:ok, _checkout} = Git.get_or_create_checkout(project, task)
    assert git!(repo, ["rev-parse", "refs/heads/#{task.branch_name}"]) == pushed <> "\n"

    assert :ok = Git.sync_checkout(task, fresh: true)
    assert git!(repo, ["rev-parse", "refs/heads/#{task.branch_name}"]) == git!(checkout, ["rev-parse", "HEAD"])
  end

  test "two starts at once make one whole repository, which both are given", %{tasks: tasks, project: project} do
    wt_path = Path.join([tasks, "feature-twice", "repo"])
    task = %Task{checkout_path: wt_path, branch_name: "feature-twice"}

    starts = for _start <- 1..4, do: Elixir.Task.async(fn -> Git.get_or_create_checkout(project, task) end)
    results = Elixir.Task.await_many(starts, 60_000)

    assert results == List.duplicate({:ok, wt_path}, 4)
    assert git!(Task.repo_path(task), ["symbolic-ref", "HEAD"]) == "refs/heads/feature-twice\n"
    refute File.exists?(Task.repo_path(task) <> ".new")
  end

  test "a repository left half made by an earlier attempt is made again rather than reused", %{
    tasks: tasks,
    project: project
  } do
    wt_path = Path.join([tasks, "feature-retried", "repo"])
    task_repo = wt_path <> ".git"
    File.mkdir_p!(Path.join(task_repo <> ".new", "leftover"))

    assert {:ok, ^wt_path} =
             Git.get_or_create_checkout(project, %Task{checkout_path: wt_path, branch_name: "feature-retried"})

    refute File.exists?(Path.join(task_repo, "leftover"))
    refute File.exists?(task_repo <> ".new")
  end

  test "a repository that cannot be moved into place is not left half made", %{tasks: tasks, project: project} do
    wt_path = Path.join([tasks, "feature-stuck-repo", "repo"])
    task_repo = wt_path <> ".git"
    expect(File, :rename, fn _from, ^task_repo -> {:error, :eacces} end)

    message = "Failed to create the task's clone at #{wt_path}: #{task_repo}: permission denied"

    assert {:error, ^message} =
             Git.get_or_create_checkout(project, %Task{checkout_path: wt_path, branch_name: "feature-stuck-repo"})

    refute File.exists?(task_repo)
    refute File.exists?(task_repo <> ".new")
  end

  test "says what git said when the task's repository cannot be set up", %{tasks: tasks, project: project} do
    wt_path = Path.join([tasks, "feature-no-config", "repo"])

    stub(Tools, :run, fn
      "git", ["config", "core.logallrefupdates" | _rest], _opts -> {"error: could not lock config file\n", 255}
      command, args, opts -> call_original(Tools, :run, [command, args, opts])
    end)

    reason = "Failed to create the task's clone at #{wt_path}: error: could not lock config file"

    assert {:error, ^reason} =
             Git.get_or_create_checkout(project, %Task{checkout_path: wt_path, branch_name: "feature-no-config"})

    refute File.exists?(wt_path <> ".git")
  end
end
