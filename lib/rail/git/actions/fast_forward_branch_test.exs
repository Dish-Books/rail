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

    Map.merge(context, %{started: started, fixed: String.trim(git!(remote, ["rev-parse", "main"]))})
  end

  test "fast-forwards the checkout and the repository, its uncommitted work merged in and still uncommitted", %{
    project: project,
    task: task,
    repo: repo,
    checkout: checkout,
    started: started,
    fixed: fixed
  } do
    File.write!(Path.join(checkout, "tracked.txt"), "one\ntwo\n")
    File.write!(Path.join(checkout, "new.ex"), "new\n")

    assert {:ok, %{from: ^started, to: ^fixed}} = Git.fast_forward_branch(project, task)

    assert git!(checkout, ["rev-parse", "HEAD"]) == fixed <> "\n"
    assert File.read!(Path.join(checkout, "tracked.txt")) == "zero\none\ntwo\n"
    assert File.read!(Path.join(checkout, "fixed.txt")) == "fixed\n"

    assert checkout |> git!(["status", "--porcelain"]) |> String.split("\n", trim: true) |> Enum.sort() ==
             [" M tracked.txt", "?? new.ex"]

    # The repository took the move from the checkout's sync, so no later sync can put the old branch back.
    assert git!(repo, ["rev-parse", "refs/heads/#{task.worktree_name}"]) == fixed <> "\n"
    assert git!(repo, ["rev-parse", "refs/rail/wip^"]) == fixed <> "\n"
    assert git!(repo, ["show", "refs/rail/wip:tracked.txt"]) == "zero\none\ntwo\n"
    assert :ok = Git.sync_checkout(task, fresh: true)
    assert git!(repo, ["rev-parse", "refs/heads/#{task.worktree_name}"]) == fixed <> "\n"

    assert {:ok, :up_to_date} = Git.fast_forward_branch(project, task)
  end

  test "leaves a branch with commits of its own where it is", %{
    project: project,
    task: task,
    repo: repo,
    checkout: checkout
  } do
    git!(checkout, ["commit", "--allow-empty", "-m", "Work of its own"])
    own = git!(checkout, ["rev-parse", "HEAD"])

    assert {:error, :own_commits} = Git.fast_forward_branch(project, task)
    assert git!(checkout, ["rev-parse", "HEAD"]) == own
    assert git!(repo, ["rev-parse", "refs/heads/#{task.worktree_name}"]) == own
  end

  test "leaves the branch where it is when its uncommitted work conflicts with the default branch", %{
    project: project,
    task: task,
    checkout: checkout,
    started: started
  } do
    File.write!(Path.join(checkout, "fixed.txt"), "mine\n")

    assert {:error, {:conflicts, ["fixed.txt"]}} = Git.fast_forward_branch(project, task)
    assert git!(checkout, ["rev-parse", "HEAD"]) == started <> "\n"
    assert File.read!(Path.join(checkout, "fixed.txt")) == "mine\n"
  end

  test "says so when the checkout moved after it synced", %{project: project, task: task, checkout: checkout} do
    stub(Git, :sync_checkout, fn _task, _opts -> :ok end)
    git!(checkout, ["commit", "--allow-empty", "-m", "Not yet synced"])
    moved = String.trim(git!(checkout, ["rev-parse", "HEAD"]))

    assert {:error, "the checkout moved to " <> ^moved <> " meanwhile"} = Git.fast_forward_branch(project, task)
  end

  test "with no checkout on disk the repository moves, its snapshot of the work with it, for the checkout made next", %{
    project: project,
    task: task,
    repo: repo,
    checkout: checkout,
    started: started,
    fixed: fixed
  } do
    File.write!(Path.join(checkout, "tracked.txt"), "one\ntwo\n")
    assert :ok = Git.sync_checkout(task)
    File.rm_rf!(checkout)

    assert {:ok, %{from: ^started, to: ^fixed}} = Git.fast_forward_branch(project, task)
    assert git!(repo, ["rev-parse", "refs/heads/#{task.worktree_name}"]) == fixed <> "\n"
    assert git!(repo, ["rev-parse", "refs/rail/wip^"]) == fixed <> "\n"

    {:ok, ^checkout} = Git.get_or_create_worktree(project, task)
    assert git!(checkout, ["rev-parse", "HEAD"]) == fixed <> "\n"
    assert File.read!(Path.join(checkout, "tracked.txt")) == "zero\none\ntwo\n"
    assert git!(checkout, ["status", "--porcelain"]) == " M tracked.txt\n"
  end

  test "moving the repository carries no snapshot taken on another head, and none that conflicts", %{
    project: project,
    task: task,
    repo: repo,
    checkout: checkout,
    started: started,
    fixed: fixed
  } do
    File.write!(Path.join(checkout, "fixed.txt"), "mine\n")
    assert :ok = Git.sync_checkout(task)
    File.rm_rf!(checkout)

    assert {:error, {:conflicts, ["fixed.txt"]}} = Git.fast_forward_branch(project, task)
    assert git!(repo, ["rev-parse", "refs/heads/#{task.worktree_name}"]) == started <> "\n"

    earlier = String.trim(git!(repo, ["commit-tree", "-p", fixed, "-m", "elsewhere", "#{started}^{tree}"]))
    git!(repo, ["update-ref", "refs/rail/wip", earlier])

    assert {:ok, %{to: ^fixed}} = Git.fast_forward_branch(project, task)
    assert git!(repo, ["rev-parse", "refs/rail/wip"]) == earlier <> "\n"
  end

  test "says what git said", %{project: project, task: task, checkout: checkout} do
    assert {:error, "fatal: " <> _no_default} = Git.fast_forward_branch(%{project | default_branch: "develop"}, task)

    File.write!(Path.join(checkout, "tracked.txt"), "one\ntwo\n")

    stub(Tools, :run, fn
      "git", ["merge-tree" | _args], _opts -> {"fatal: merge-tree failed\n", 128}
      command, args, opts -> Mimic.call_original(Tools, :run, [command, args, opts])
    end)

    assert {:error, "fatal: merge-tree failed"} = Git.fast_forward_branch(project, task)
  end

  describe "under the docker runtime" do
    setup do
      stub(Rail, :sandbox_runtime, fn -> :docker end)
      :ok
    end

    test "asks the running sandbox to move its checkout to the default branch, then syncs it", %{
      project: project,
      task: %{worktree_path: path, worktree_name: branch} = task,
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

    test "with no sandbox running the repository moves, and the sandbox's next checkout is told where to", %{
      project: project,
      task: task,
      repo: repo,
      checkout: checkout,
      started: started,
      fixed: fixed
    } do
      # Synced as the sandbox does before it stops.
      File.write!(Path.join(checkout, "tracked.txt"), "one\ntwo\n")
      stub(Rail, :sandbox_runtime, fn -> :local end)
      assert :ok = Git.sync_checkout(task)
      stub(Rail, :sandbox_runtime, fn -> :docker end)
      stub(Tools, :call_sandbox, fn _task, _method, _params -> {:error, :not_running} end)

      assert {:ok, %{from: ^started, to: ^fixed}} = Git.fast_forward_branch(project, task)
      assert git!(repo, ["rev-parse", "refs/heads/#{task.worktree_name}"]) == fixed <> "\n"
      assert git!(repo, ["show", "refs/rail/wip:tracked.txt"]) == "zero\none\ntwo\n"
      assert {:ok, %{"head" => ^fixed}} = Git.checkout_params(project, task)
    end
  end
end
