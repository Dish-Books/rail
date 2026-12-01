defmodule Rail.Git.Actions.SyncCheckout do
  @moduledoc """
  Brings a task's repository up to date with its checkout: the branch as the checkout has it, its CI receipts, and its
  uncommitted work as `refs/rail/wip`, a commit on the branch whose tree is the working tree, untracked files in and
  ignored ones out. The sandbox pushes them itself when asked.
  """

  import Rail.Git.Utils.TaskBranch
  import Rail.Git.Utils.WithCloneLock

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools

  @doc """
  Syncs `task`'s checkout into its repository, unless a sync started within `Rail.checkout_sync_ms/0`, since a diff
  reads it many times over; `fresh: true` syncs regardless. Returns `:ok`, also when there is no checkout to sync or
  its sandbox is stopped, having synced before it stopped, or `{:error, reason}`.
  """
  def sync_checkout(%Task{} = task, opts \\ []) do
    key = {Rail.Git, :synced, task.id}
    window = Rail.checkout_sync_ms()

    # One at a time per task, so a read waiting on another's sync finds it done rather than syncing again.
    with_clone_lock(Task.repo_path(task), fn ->
      started = :persistent_term.get(key, nil)
      now = System.monotonic_time(:millisecond)

      if opts[:fresh] != true and is_integer(started) and now - started < window do
        :ok
      else
        # Written only when kept, since each write of a persistent term costs the node a sweep.
        if window > 0, do: :persistent_term.put(key, now)
        sync(task)
      end
    end)
  end

  defp sync(%Task{checkout_path: path} = task) do
    case Tools.call_sandbox(task, "sync", %{"path" => path, "branch" => task_branch(task)}) do
      {:ok, _synced} -> :ok
      {:error, :not_running} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
