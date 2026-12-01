defmodule Rail.Git.Actions.FastForwardBranchTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Tools

  setup do
    %{remote: remote, clone: clone, checkout: checkout} = context = create_task_checkout()
    started = String.trim(git!(checkout, ["rev-parse", "HEAD"]))
    # A fix lands on main after the task started.
    File.write!(Path.join(remote, "tracked.txt"), "zero\none\n")
    File.write!(Path.join(remote, "fixed.txt"), "fixed\n")
    git!(remote, ["add", "."])
    git!(remote, ["commit", "-m", "The fix"])
    git!(clone, ["fetch", "--quiet", "origin"])

    # The checkout stands in for the sandbox's, which only ever reaches the repository through its own pushes: here
    # none, as no sandbox is running unless a test says so.
    stub(Tools, :call_sandbox, fn _task, _method, _params -> {:error, :not_running} end)

    Map.merge(context, %{started: started, fixed: String.trim(git!(remote, ["rev-parse", "main"]))})
  end

  test "asks the running sandbox to move its checkout to the default branch, then syncs it", %{
    project: project,
    task: %{checkout_path: path, branch_name: branch} = task,
    repo: repo,
    started: started,
    fixed: fixed
  } do
    expect(Tools, :call_sandbox, 3, fn
      ^task, "sync", %{"path" => ^path, "branch" => ^branch} ->
        {:ok, %{}}

      ^task, "checkout", %{"path" => ^path, "branch" => ^branch, "head" => ^fixed, "config" => %{}} ->
        {:ok, %{"created" => false, "head" => fixed}}
    end)

    assert {:ok, %{from: ^started, to: ^fixed}} = Git.fast_forward_branch(project, task)
    # The repository takes the move from the sandbox's sync, never on its own while the checkout could undo it.
    assert git!(repo, ["rev-parse", "refs/heads/#{branch}"]) == started <> "\n"
  end

  test "says why the sandbox's checkout stayed where it was", %{project: project, task: task} do
    for {reply, said} <- [
          {{:ok, %{"head" => "abc", "kept" => "diverged"}}, {:error, :own_commits}},
          {{:ok, %{"head" => "abc", "kept" => "conflicts", "paths" => ["a.ex"]}}, {:error, {:conflicts, ["a.ex"]}}},
          {{:ok, %{"head" => "abc"}}, {:error, "the sandbox's checkout stayed at abc"}},
          {{:ok, %{"created" => false}}, {:error, "the sandbox's checkout stayed at its commit"}},
          {{:error, :timeout}, {:error, :timeout}}
        ] do
      stub(Tools, :call_sandbox, fn
        _task, "sync", _params -> {:ok, %{}}
        _task, "checkout", _params -> reply
      end)

      assert Git.fast_forward_branch(project, task) == said
    end

    stub(Tools, :call_sandbox, fn _task, "sync", _params -> {:error, :timeout} end)
    assert {:error, :timeout} = Git.fast_forward_branch(project, task)

    stub(Git, :checkout_params, fn _project, _task -> {:error, "/clone/.env: permission denied"} end)
    stub(Tools, :call_sandbox, fn _task, "sync", _params -> {:ok, %{}} end)
    assert {:error, "/clone/.env: permission denied"} = Git.fast_forward_branch(project, task)
  end

  test "with no sandbox running the repository moves, its snapshot of the work merged onto the new head, and the sandbox's next checkout is told where to",
       %{project: project, task: task, repo: repo, checkout: checkout, started: started, fixed: fixed} do
    # The work the sandbox synced before it stopped.
    File.write!(Path.join(checkout, "tracked.txt"), "one\ntwo\n")
    wip = String.trim(git!(checkout, ["stash", "create"]))
    git!(checkout, ["push", "--quiet", repo, "#{wip}:refs/rail/wip"])

    assert {:ok, %{from: ^started, to: ^fixed}} = Git.fast_forward_branch(project, task)
    assert git!(repo, ["rev-parse", "refs/heads/#{task.branch_name}"]) == fixed <> "\n"
    assert git!(repo, ["rev-parse", "refs/rail/wip^"]) == fixed <> "\n"
    assert git!(repo, ["show", "refs/rail/wip:tracked.txt"]) == "zero\none\ntwo\n"
    assert git!(repo, ["show", "refs/rail/wip:fixed.txt"]) == "fixed\n"
    assert {:ok, %{"head" => ^fixed}} = Git.checkout_params(project, task)

    assert {:ok, :up_to_date} = Git.fast_forward_branch(project, task)
  end

  test "moves a branch with no snapshot, and carries none taken on another head", %{
    project: project,
    task: task,
    repo: repo,
    started: started,
    fixed: fixed
  } do
    assert {:ok, %{to: ^fixed}} = Git.fast_forward_branch(project, task)
    assert {_none, 128} = Tools.run("git", ["rev-parse", "--verify", "refs/rail/wip"], cd: repo)

    git!(repo, ["update-ref", "refs/heads/#{task.branch_name}", started])
    earlier = String.trim(git!(repo, ["commit-tree", "-p", fixed, "-m", "elsewhere", "#{started}^{tree}"]))
    git!(repo, ["update-ref", "refs/rail/wip", earlier])

    assert {:ok, %{to: ^fixed}} = Git.fast_forward_branch(project, task)
    assert git!(repo, ["rev-parse", "refs/rail/wip"]) == earlier <> "\n"
  end

  test "leaves the branch where it is when its snapshot of the work conflicts with the default branch", %{
    project: project,
    task: task,
    repo: repo,
    checkout: checkout,
    started: started
  } do
    File.write!(Path.join(checkout, "tracked.txt"), "zero!\none\n")
    wip = String.trim(git!(checkout, ["stash", "create"]))
    git!(checkout, ["push", "--quiet", repo, "#{wip}:refs/rail/wip"])

    assert {:error, {:conflicts, ["tracked.txt"]}} = Git.fast_forward_branch(project, task)
    assert git!(repo, ["rev-parse", "refs/heads/#{task.branch_name}"]) == started <> "\n"
    assert git!(repo, ["rev-parse", "refs/rail/wip"]) == wip <> "\n"
  end

  test "leaves a branch with commits of its own where it is", %{
    project: project,
    task: task,
    repo: repo,
    started: started
  } do
    own = String.trim(git!(repo, ["commit-tree", "-p", started, "-m", "Work of its own", "#{started}^{tree}"]))
    git!(repo, ["update-ref", "refs/heads/#{task.branch_name}", own])

    assert {:error, :own_commits} = Git.fast_forward_branch(project, task)
    assert git!(repo, ["rev-parse", "refs/heads/#{task.branch_name}"]) == own <> "\n"
  end

  test "says what git said", %{project: project, task: task, repo: repo, checkout: checkout} do
    assert {:error, "fatal: " <> _no_default} = Git.fast_forward_branch(%{project | default_branch: "develop"}, task)

    File.write!(Path.join(checkout, "tracked.txt"), "one\ntwo\n")
    wip = String.trim(git!(checkout, ["stash", "create"]))
    git!(checkout, ["push", "--quiet", repo, "#{wip}:refs/rail/wip"])

    stub(Tools, :run, fn
      "git", ["merge-tree" | _args], _opts -> {"fatal: merge-tree failed\n", 128}
      command, args, opts -> Mimic.call_original(Tools, :run, [command, args, opts])
    end)

    assert {:error, "fatal: merge-tree failed"} = Git.fast_forward_branch(project, task)
  end
end
