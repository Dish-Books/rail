defmodule Rail.Support.Actions.RecoverSupportDrafts do
  @moduledoc """
  Finds drafting conversations that no pass will ever finish. A deploy stops Rail mid-pass: Oban cancels the job or
  leaves it executing, `Rail.Tools.Boot` ends the pass's pod, and nothing else runs it again.
  """

  import Ecto.Query

  alias Rail.Repo
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Workers.RunSupportAgent

  @worker inspect(RunSupportAgent)
  @live ["available", "scheduled", "executing", "retryable"]
  @shutdown "{:cancel, :shutdown}"

  @doc """
  Queues a pass again for each drafting conversation whose pass died with the last node, was shut down or is
  missing. A pass claimed before this node booted is released, so the new one runs at once. Ends drafting with an
  error on one whose last pass stopped any other way. A job queued in the last minute counts as running.
  Returns how many it queued and how many it ended.
  """
  def recover_support_drafts do
    booted_at = Rail.booted_at()
    settled = DateTime.shift(DateTime.utc_now(), minute: -1)

    from(c in Conversation, where: not is_nil(c.drafting_since), select: {c.id, c.agent_started_at})
    |> Repo.all()
    |> Enum.reduce(%{queued: 0, ended: 0}, fn {id, agent_started_at}, counts ->
      case classify(agent_started_at, latest_job(id), booted_at, settled) do
        :running -> counts
        :release -> id |> release(booted_at) |> queue(counts)
        :queue -> queue(id, counts)
        :end -> stop(id, counts)
      end
    end)
  end

  defp latest_job(id) do
    Repo.one(
      from j in Oban.Job,
        where: j.worker == ^@worker and fragment("?->>'conversation_id'", j.args) == ^id,
        order_by: [desc: j.id],
        limit: 1
    )
  end

  defp classify(%DateTime{} = agent_started_at, job, booted_at, settled) do
    if DateTime.before?(agent_started_at, booted_at), do: :release, else: classify_job(job, booted_at, settled)
  end

  defp classify(nil, job, booted_at, settled), do: classify_job(job, booted_at, settled)

  defp classify_job(nil, _booted_at, _settled), do: :queue

  defp classify_job(%Oban.Job{state: "executing", attempted_at: %DateTime{} = at}, booted_at, _settled) do
    if DateTime.before?(at, booted_at), do: :queue, else: :running
  end

  defp classify_job(%Oban.Job{state: state}, _booted_at, _settled) when state in @live, do: :running

  defp classify_job(%Oban.Job{} = job, _booted_at, settled) do
    cond do
      DateTime.after?(job.inserted_at, settled) -> :running
      job.state == "completed" -> :queue
      job.state == "cancelled" and shutdown?(job) -> :queue
      true -> :end
    end
  end

  defp shutdown?(%Oban.Job{errors: errors}) do
    case List.last(errors) do
      %{"error" => error} when is_binary(error) -> String.ends_with?(error, @shutdown)
      _none -> false
    end
  end

  defp release(id, booted_at) do
    Repo.update_all(from(c in Conversation, where: c.id == ^id and c.agent_started_at < ^booted_at),
      set: [agent_started_at: nil, mcp_token_hash: nil]
    )

    id
  end

  defp queue(id, counts) do
    {:ok, _job} = Oban.insert(RunSupportAgent.new(%{"conversation_id" => id}))
    %{counts | queued: counts.queued + 1}
  end

  defp stop(id, counts) do
    Repo.update_all(from(c in Conversation, where: c.id == ^id and not is_nil(c.drafting_since)),
      set: [
        drafting_since: nil,
        agent_started_at: nil,
        mcp_token_hash: nil,
        agent_error: "The agent's pass stopped before it finished. Ask for a draft again."
      ]
    )

    Phoenix.PubSub.broadcast(Rail.PubSub, "support", {:support_changed, id})
    %{counts | ended: counts.ended + 1}
  end
end
