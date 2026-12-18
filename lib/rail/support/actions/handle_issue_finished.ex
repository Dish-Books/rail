defmodule Rail.Support.Actions.HandleIssueFinished do
  @moduledoc false

  import Ecto.Query
  import Rail.Support.Utils.RequestSupportDraft

  alias Rail.Issues.Schemas.Issue
  alias Rail.Repo
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Schemas.Item
  alias Rail.Triage.Schemas.Item, as: TriageItem
  alias Rail.Triage.Schemas.Thread

  @doc """
  Brings every conversation linked to a ticket that just reached Done or Canceled back to Waiting, and asks the agent
  for a follow-up.
  """
  def handle_issue_finished(%Issue{id: issue_id, project_id: project_id, state: state} = issue)
      when state in [:done, :canceled] do
    tracked = from(i in Item, where: i.existing_issue_id == ^issue_id, select: i.conversation_id)

    triaged =
      from(t in TriageItem,
        join: th in Thread,
        on: th.id == t.thread_id,
        where: th.project_id == ^project_id,
        where: t.created_issue_id == ^issue_id or t.existing_issue_id == ^issue_id,
        select: th.support_conversation_id
      )

    {:ok, reopened} =
      Repo.transaction(fn ->
        from(c in Conversation,
          where: c.project_id == ^project_id,
          where:
            c.id in ^List.wrap(issue.support_conversation_id) or c.id in subquery(tracked) or
              c.id in subquery(triaged),
          order_by: [asc: c.id],
          lock: "FOR UPDATE"
        )
        |> Repo.all()
        |> Repo.preload(Conversation.issue_preloads())
        |> Enum.filter(&Enum.any?(Conversation.calculate_issues(&1), fn %Issue{id: id} -> id == issue_id end))
        |> Enum.map(&(&1 |> Conversation.reopen_changeset() |> Repo.update!()))
      end)

    Enum.each(reopened, &({:ok, _conversation} = request_support_draft(&1)))
  end
end
