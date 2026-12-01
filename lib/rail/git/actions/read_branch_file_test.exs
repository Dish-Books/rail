defmodule Rail.Git.Actions.ReadBranchFileTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task

  setup do
    create_task_checkout()
  end

  test "a new task's branch is the default branch it started from", %{task: task} do
    assert {:ok, "one\n"} = Git.read_branch_file(task, "tracked.txt")
  end

  test "reads the branch as the sandbox last synced it, not its uncommitted work", %{task: task, checkout: checkout} do
    File.mkdir_p!(Path.join(checkout, ".rail"))
    File.write!(Path.join(checkout, ".rail/sandbox.yml"), "image: committed\n")
    git!(checkout, ["add", "."])
    git!(checkout, ["commit", "-m", "the sandbox"])
    File.write!(Path.join(checkout, ".rail/sandbox.yml"), "image: uncommitted\n")
    assert :ok = Git.sync_checkout(task, fresh: true)

    assert {:ok, "image: committed\n"} = Git.read_branch_file(task, ".rail/sandbox.yml")
  end

  test "a file the branch does not have is missing", %{task: task} do
    assert {:error, :missing} = Git.read_branch_file(task, ".rail/sandbox.yml")
  end

  test "a task whose repository is gone has nothing to read", %{task: task} do
    File.rm_rf!(Task.repo_path(task))

    assert {:error, :missing} = Git.read_branch_file(task, "tracked.txt")
  end

  test "reads the branch named by the task's id when it has no branch name", %{project: project, task: task} do
    task = %{task | id: "tsk_read_by_id", branch_name: nil, checkout_path: task.checkout_path <> "-by-id"}
    on_exit(fn -> File.rm_rf(Task.repo_path(task)) end)
    {:ok, _path} = Git.get_or_create_checkout(project, task)

    assert {:ok, "one\n"} = Git.read_branch_file(task, "tracked.txt")
  end
end
