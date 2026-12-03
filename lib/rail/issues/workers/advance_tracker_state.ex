defmodule Rail.Issues.Workers.AdvanceTrackerState do
  @moduledoc """
  Moves a ticket's status forward to where its task's stage has reached.

  Only ever forward, judged against the row as it is now: somebody may have moved
  the ticket further by hand, and a send-back to the engineer must not undo In Review.

  One job per issue at a time, so two can never race their writes. That job covers
  any later stage: it reads the stage when it runs, and runs again if it moved meanwhile.
  """
  use Oban.Worker,
    queue: :issues,
    max_attempts: 5,
    unique: [keys: [:issue_id], states: :incomplete, period: :infinity]

  import Ecto.Query

  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Tracker
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"issue_id" => issue_id}}) do
    case Repo.get(Issue, issue_id) do
      %Issue{} = issue -> advance(%{Repo.preload(issue, :project) | task: task(issue)})
      nil -> :ok
    end
  end

  defp advance(%Issue{task: %Task{stage: stage} = task} = issue)
       when stage in [:plan, :custom, :engineer, :review, :finalize, :merged] do
    target =
      case stage do
        :merged -> :done
        stage when stage in [:review, :finalize] -> :in_review
        _plan_custom_or_engineer -> :in_progress
      end

    result = Tracker.advance_issue(issue, target)

    cond do
      result != :ok -> result
      match?(%Task{stage: ^stage}, Repo.reload(task)) -> :ok
      true -> {:snooze, 1}
    end
  end

  defp advance(%Issue{}), do: :ok

  defp task(%Issue{id: issue_id}) do
    case Repo.one(from(t in Task, where: t.issue_id == ^issue_id, order_by: [desc: t.inserted_at, desc: t.id], limit: 1)) do
      %Task{cleaned_up_at: nil} = task -> task
      %Task{stage: :merged} = task -> task
      %Task{} -> nil
      nil -> nil
    end
  end
end
