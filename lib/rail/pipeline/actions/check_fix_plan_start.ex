defmodule Rail.Pipeline.Actions.CheckFixPlanStart do
  @moduledoc """
  Whether a waiting fix plan can start its round as the task stands, so nothing the person meant for it is left behind:
  every question answered or dismissed, every finding ruled, every finding ruled New issue filed, and none of the
  approver's comments on the plan or in the Review tray unsent, since starting drops the one and strands the other.
  Start fix round asks this, and so does the page that offers it.
  """

  import Ecto.Query
  import Rail.Pipeline.Utils.CheckAnswered

  alias Rail.Pipeline.Schemas.DiffComment
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.FindingComment
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.ScreenComment
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Returns `:ok`, or `{:error, reason}`: `{:unanswered_questions, count}`, `{:undecided_findings, count}`,
  `{:unfiled_issues, count}` or `{:unsent_comments, count}`. `findings` are the task's. A scope with no user has no
  comments of its own.
  """
  def check_fix_plan_start(%Scope{} = scope, %Task{} = task, findings) do
    with :ok <- check_answered(task),
         :ok <- counted(Enum.count(findings, &Finding.undecided?/1), :undecided_findings),
         :ok <- counted(Enum.count(findings, &Finding.awaiting_issue?/1), :unfiled_issues) do
      counted(unsent(scope, task), :unsent_comments)
    end
  end

  defp counted(0, _reason), do: :ok
  defp counted(count, reason), do: {:error, {reason, count}}

  defp unsent(%Scope{user: %{id: user_id}}, %Task{id: task_id}) do
    plan = from(c in PlanComment, where: c.target == :fix_plan)

    Enum.sum(
      for query <- [plan, FindingComment, DiffComment, ScreenComment] do
        Repo.aggregate(
          from(c in query, where: c.task_id == ^task_id and c.user_id == ^user_id and c.status == :unsent),
          :count
        )
      end
    )
  end

  defp unsent(%Scope{}, %Task{}), do: 0
end
