defmodule Rail.Support.Actions.RecoverSupportDrafts do
  @moduledoc """
  Finds drafting conversations that no pass will ever finish. Oban cancels a job whose node shuts down mid-pass,
  such as on a deploy, and nothing else runs it again.
  """

  import Ecto.Query

  alias Rail.Repo
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Workers.RunSupportAgent

  @worker inspect(RunSupportAgent)
  @live ["available", "scheduled", "executing", "retryable"]
  @shutdown "{:cancel, :shutdown}"

  @doc """
  Queues a pass again for each drafting conversation whose last pass was shut down or is missing, and ends drafting
  with an error on one whose last pass stopped any other way. A job queued in the last minute counts as running.
  Returns how many it queued and how many it ended.
  """
  def recover_support_drafts do
    settled = DateTime.shift(DateTime.utc_now(), minute: -1)

    from(c in Conversation, where: not is_nil(c.drafting_since), select: c.id)
    |> Repo.all()
    |> Enum.map(&{&1, latest_job(&1)})
    |> Enum.reduce(%{queued: 0, ended: 0}, fn {id, job}, counts ->
      case classify(job, settled) do
        :running -> counts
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

  defp classify(nil, _settled), do: :queue
  defp classify(%Oban.Job{state: state}, _settled) when state in @live, do: :running

  defp classify(%Oban.Job{} = job, settled) do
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
