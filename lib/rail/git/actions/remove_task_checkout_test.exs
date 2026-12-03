defmodule Rail.Git.Actions.RemoveTaskCheckoutTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools

  setup do
    create_task_checkout()
  end

  test "ends a task's sandbox, deletes its repository, any checkout and its branch's folder, and leaves the project's clone as it was",
       %{clone: clone, project: project, task: task, repo: repo, checkout: checkout} do
    git!(clone, ["branch", task.branch_name])
    refs = git!(clone, ["show-ref"])
    expect(Tools, :end_task_sandbox, fn ^task -> :ok end)

    assert :ok = Git.remove_task_checkout(project, task)

    refute File.exists?(checkout)
    refute File.exists?(repo)
    refute File.exists?(Path.dirname(checkout))
    assert git!(clone, ["show-ref"]) == refs
  end

  test "forgets when the task last synced, so a checkout made again is synced at once", %{project: project, task: task} do
    stub(Rail, :checkout_sync_ms, fn -> 60_000 end)
    assert :ok = Git.sync_checkout(task)

    assert :ok = Git.remove_task_checkout(project, task)
    {:ok, _path} = Git.get_or_create_checkout(project, task)
    expect(Tools, :call_sandbox, fn ^task, "sync", _params -> {:ok, %{}} end)

    assert :ok = Git.sync_checkout(task)
  end

  test "deletes a repository and checkout left half made, and keeps a branch's folder that still holds something", %{
    project: project,
    task: task
  } do
    folder = Path.join(System.tmp_dir!(), "rail_remove_half_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(folder) end)
    half = %{task | checkout_path: Path.join(folder, "repo"), branch_name: nil}
    File.mkdir_p!(half.checkout_path <> ".new/.git")
    File.mkdir_p!(Task.repo_path(half) <> ".new")
    File.mkdir_p!(Path.join(folder, "other"))

    assert :ok = Git.remove_task_checkout(project, half)

    refute File.exists?(half.checkout_path <> ".new")
    refute File.exists?(Task.repo_path(half) <> ".new")
    assert File.dir?(Path.join(folder, "other"))
  end
end
