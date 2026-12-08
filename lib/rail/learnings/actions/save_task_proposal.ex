defmodule Rail.Learnings.Actions.SaveTaskProposal do
  @moduledoc """
  The curator on a task proposing a rule change, or revising one of its own still pending. It only ever proposes:
  a draft is a `proposed` rule until it is approved. A revise clears the Approve or Reject a person chose, since
  they chose it for what the proposal said before. A rule already being promoted, by a proposal waiting on a person or an
  issue not yet finished, is not proposed for promotion again.
  """

  import Ecto.Query
  import Rail.Learnings.Utils.BroadcastLearningsChanged
  import Rail.Learnings.Utils.EnqueueEmbedding
  import Rail.Learnings.Utils.ListPromotions

  alias Rail.Learnings.Schemas.Learning
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Learnings.Schemas.Observation
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @draft_fields [:rule, :why, :kind, :roles, :path_glob]

  @doc """
  Saves `attrs` as a proposal of `task`'s. Returns `{:ok, proposal}`, or `{:error, reason}`: `:already_decided`,
  `:not_found` for a proposal not this task's or a rule not active in its project, `:bad_action`, `:unchanged` for a
  rewrite that keeps the rule's wording, `{:promotion_underway, promotion}` for a rule already being promoted, or the
  invalid changeset.
  """
  def save_task_proposal(%Task{} = task, attrs) do
    attrs = Map.reject(attrs, fn {_key, value} -> value in [nil, []] end)

    result =
      Repo.transaction(fn ->
        case save(task, attrs) do
          {:ok, proposal} -> proposal
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, %LearningProposal{} = proposal} <- result do
      enqueue_embedding([Repo.preload(proposal, :learning).learning])
      broadcast_learnings_changed(task.project_id)
      {:ok, proposal}
    end
  end

  defp save(%Task{id: task_id, project_id: project_id}, %{proposal: proposal_id} = attrs) when is_binary(proposal_id) do
    query =
      from p in LearningProposal,
        where: p.id == ^proposal_id and p.project_id == ^project_id and p.task_id == ^task_id,
        lock: "FOR UPDATE"

    case Repo.one(query) do
      %LearningProposal{status: :pending} = proposal -> revise(Repo.preload(proposal, :learning), attrs)
      %LearningProposal{} -> {:error, :already_decided}
      nil -> {:error, :not_found}
    end
  end

  defp save(%Task{} = task, %{action: "add"} = attrs) do
    with {:ok, draft} <- insert_draft(task.project_id, attrs),
         do: insert_proposal(task, :add, draft.id, [], evidence(task, attrs))
  end

  defp save(%Task{} = task, %{action: "rewrite"} = attrs) do
    with {:ok, rule} <- live_rule(task.project_id, attrs[:target]),
         :ok <- reworded(rule, attrs),
         {:ok, draft} <- insert_draft(task.project_id, attrs) do
      insert_proposal(task, :rewrite, draft.id, [rule.id], attrs)
    end
  end

  defp save(%Task{} = task, %{action: "retire"} = attrs) do
    with {:ok, rule} <- live_rule(task.project_id, attrs[:target]),
         do: insert_proposal(task, :retire, rule.id, [], attrs)
  end

  defp save(%Task{} = task, %{action: "promote"} = attrs) do
    promote_to = Enum.find(LearningProposal.promote_targets(), &(Atom.to_string(&1) == attrs[:promote_to]))

    with {:ok, rule} <- live_rule(task.project_id, attrs[:target]),
         true <- promote_to != nil || {:error, :bad_action},
         :ok <- not_promoted(task.project_id, rule),
         do: insert_proposal(task, :promote, rule.id, [], Map.put(attrs, :promote_to, promote_to))
  end

  defp save(%Task{}, _attrs), do: {:error, :bad_action}

  defp not_promoted(project_id, %Learning{id: id}) do
    case list_promotions(project_id) do
      %{^id => promotion} -> {:error, {:promotion_underway, promotion}}
      %{} -> :ok
    end
  end

  defp reworded(%Learning{rule: rule}, attrs) do
    if String.trim(attrs[:rule] || "") == rule, do: {:error, :unchanged}, else: :ok
  end

  defp revise(%LearningProposal{action: :add, task_id: task_id} = proposal, %{evidence: _ids} = attrs) do
    proposal
    |> Ecto.Changeset.change(evidence_ids: evidence(%Task{id: task_id}, attrs).evidence_ids)
    |> Repo.update!()
    |> Map.put(:learning, proposal.learning)
    |> revise(Map.delete(attrs, :evidence))
  end

  defp revise(%LearningProposal{action: action, learning: draft} = proposal, attrs) when action in [:add, :rewrite] do
    with {:ok, _draft} <- draft |> Learning.changeset(Map.take(attrs, @draft_fields)) |> Repo.update(),
         do: retitle(proposal, attrs)
  end

  defp revise(%LearningProposal{} = proposal, attrs), do: retitle(proposal, attrs)

  defp retitle(%LearningProposal{} = proposal, attrs) do
    proposal
    |> Ecto.Changeset.change(Map.take(attrs, [:title, :summary]))
    |> Ecto.Changeset.change(choice: nil, decided_by_id: nil, decided_at: nil)
    |> Repo.update()
  end

  defp live_rule(project_id, id) when is_binary(id) do
    query =
      from l in Learning, where: l.id == ^id and l.project_id == ^project_id and l.status == :active

    case Repo.one(query) do
      %Learning{} = rule -> {:ok, rule}
      nil -> {:error, :not_found}
    end
  end

  defp live_rule(_project_id, _missing), do: {:error, :not_found}

  defp insert_draft(project_id, attrs) do
    %Learning{project_id: project_id, status: :proposed}
    |> Learning.changeset(Map.take(attrs, @draft_fields))
    |> Repo.insert()
  end

  defp evidence(%Task{id: task_id}, attrs) do
    {ids, attrs} = Map.pop(attrs, :evidence, [])
    ids = Enum.filter(List.wrap(ids), &is_binary/1)
    found = Repo.all(from o in Observation, where: o.task_id == ^task_id and o.id in ^ids, select: o.id)
    Map.put(attrs, :evidence_ids, found)
  end

  defp insert_proposal(%Task{} = task, action, learning_id, target_ids, attrs) do
    proposed = %{action: action, learning_id: learning_id, target_ids: target_ids}

    %LearningProposal{project_id: task.project_id, task_id: task.id}
    |> LearningProposal.changeset(Map.merge(Map.take(attrs, [:title, :summary, :evidence_ids, :promote_to]), proposed))
    |> Repo.insert()
  end
end
