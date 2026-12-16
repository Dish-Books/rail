defmodule Rail.Git.Workers.RestoreTaskRepo do
  @moduledoc """
  Makes again a task's repository that Rail's disk lost, then has its sandbox sync into it what only the sandbox's disk
  holds: commits not yet pushed, CI receipts and uncommitted work. A stopped sandbox gets a pod for it first, and the
  job waits for it without holding up the page that asked.

  A branch `origin` no longer has cannot be fetched again by retrying, so that restore is cancelled, and a cancelled
  restore stands for an hour before a read of the task may ask again.
  """
  use Oban.Worker,
    queue: :git,
    max_attempts: 3,
    unique: [keys: [:task_id], period: {1, :hour}, states: [:available, :scheduled, :executing, :retryable, :cancelled]]

  import Ecto.Query

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.Sandbox

  @wait_seconds 10

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"task_id" => task_id}, inserted_at: inserted_at}) do
    with %Task{cleaned_up_at: nil} = task <- Repo.preload(Repo.get(Task, task_id), :project),
         {:ok, _checkout} <- Git.get_or_create_checkout(task.project, task) do
      claim = Repo.one(from s in Sandbox, where: s.task_id == ^task_id and s.status != :ended, select: s.status)
      restore(task, claim, inserted_at)
    else
      {:error, reason} -> if branch_gone?(reason), do: {:cancel, reason}, else: {:error, reason}
      _gone_or_cleaned_up -> :ok
    end
  end

  defp branch_gone?(reason), do: is_binary(reason) and String.contains?(reason, "couldn't find remote ref refs/heads/")

  defp restore(%Task{} = task, :running, _inserted_at) do
    with :ok <- Git.sync_checkout(task, fresh: true), do: restored(task)
  end

  defp restore(%Task{} = task, :stopped, inserted_at) do
    with :ok <- waiting(inserted_at),
         {:ok, %Sandbox{}} <- Tools.start_task_sandbox(task),
         do: {:snooze, @wait_seconds}
  end

  defp restore(%Task{}, :starting, inserted_at) do
    with :ok <- waiting(inserted_at), do: {:snooze, @wait_seconds}
  end

  defp restore(%Task{} = task, nil, _inserted_at), do: restored(task)

  defp waiting(inserted_at) do
    if DateTime.diff(DateTime.utc_now(), inserted_at, :millisecond) > Rail.k8s_ready_ms(),
      do: {:cancel, "The task's sandbox did not come up to sync its checkout."},
      else: :ok
  end

  defp restored(%Task{id: task_id}) do
    Phoenix.PubSub.broadcast(Rail.PubSub, "pipeline", {:pipeline_changed, task_id})
    :ok
  end
end
