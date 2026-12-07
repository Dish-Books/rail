defmodule Rail.Learnings.Utils.ListPromotions do
  @moduledoc """
  The rules of a project already on their way out of the knowledge base: a promotion waiting on a person, or one
  approved whose issue is not finished. A rule with one is not proposed for promotion again.
  """

  import Ecto.Query

  alias Rail.Issues.Schemas.Issue
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Repo

  @doc """
  Returns a map of each promoted rule's id to its promotion, its issue loaded.
  """
  def list_promotions(project_id) when is_binary(project_id) do
    finished = Issue.finished_states()

    from(p in LearningProposal,
      left_join: i in assoc(p, :issue),
      where: p.project_id == ^project_id and p.action == :promote,
      where: p.status == :pending or (p.status == :approved and i.state not in ^finished),
      order_by: [asc: p.inserted_at, asc: p.id],
      preload: [issue: i]
    )
    |> Repo.all()
    |> Map.new(&{&1.learning_id, &1})
  end

  @doc "Where `promotion` stands, as the line a curator reads beside its rule."
  def describe_promotion(%LearningProposal{status: :pending} = promotion),
    do: "Proposal #{promotion.id} to promote it to #{label(promotion)} waits on a person."

  def describe_promotion(%LearningProposal{issue: %Issue{} = issue} = promotion),
    do: "#{issue.identifier} moves it into #{label(promotion)} and is not finished."

  defp label(%LearningProposal{promote_to: promote_to}), do: LearningProposal.promote_label(promote_to || :claude_md)
end
