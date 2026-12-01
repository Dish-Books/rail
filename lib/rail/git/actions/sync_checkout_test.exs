defmodule Rail.Git.Actions.SyncCheckoutTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Tools

  setup do
    create_task_checkout()
  end

  test "asks the sandbox to sync, at the checkout's path and on the task's branch", %{
    task: %{checkout_path: path, branch_name: branch} = task
  } do
    expect(Tools, :call_sandbox, fn ^task, "sync", %{"path" => ^path, "branch" => ^branch} ->
      {:ok, %{"head" => "abc", "wip" => "def"}}
    end)

    assert :ok = Git.sync_checkout(task)
  end

  test "a sync started within the window counts, unless the caller wants it fresh", %{task: task, checkout: checkout} do
    stub(Rail, :checkout_sync_ms, fn -> 60_000 end)
    assert :ok = Git.sync_checkout(task)
    File.write!(Path.join(checkout, "new.ex"), "new\n")

    assert Git.list_changed_paths(task) == []

    assert :ok = Git.sync_checkout(task, fresh: true)
    assert Git.list_changed_paths(task) == ["new.ex"]
  end

  test "a stopped sandbox synced before it stopped, so its work is read as it last synced", %{
    task: task,
    checkout: checkout
  } do
    stub(Tools, :call_sandbox, fn _task, "sync", _params -> {:error, :not_running} end)
    File.write!(Path.join(checkout, "new.ex"), "new\n")

    assert :ok = Git.sync_checkout(task)
    # Here it never synced, so the branch alone stands for it.
    refute Git.checkout_dirty?(task)
  end

  test "a refused call says why", %{task: task} do
    stub(Tools, :call_sandbox, fn _task, "sync", _params -> {:error, "git push: no space left on device"} end)

    assert {:error, "git push: no space left on device"} = Git.sync_checkout(task)
  end
end
