defmodule Rail.Pipeline.Actions.StartOrResumeRun do
  @moduledoc false

  import Ecto.Query

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Repo

  @doc """
  Marks the run for a task/role pair as running, creating it on first use. QA and the demo have one per platform,
  which `platform:` names.

  A resumed run keeps its history and, unless `fresh: true`, its conversation. The worktree is
  fingerprinted here and stamped on the row, so later gates can tell whether the
  tree moved underneath them.

  `stage_outcome` goes back to `:in_progress`: this run's stage is starting over,
  so whatever it concluded last time no longer stands and it has to say so again.

  The row comes back with its task and its role loaded: the run is
  the handle the spawn path works from, and it has to be enough on its own.
  """
  def start_or_resume_run(task, role, checkout_path, opts \\ []) do
    {head_sha, dirty_digest} = fingerprint(task, checkout_path)

    attrs = %{
      status: :running,
      stage_outcome: :in_progress,
      started_at: DateTime.utc_now(),
      error: nil,
      # Starting a run again is a person stepping in, as a message is, so CI sends its failures back again.
      ci_failure_streak: 0,
      stage_fingerprint_head_sha: head_sha,
      stage_fingerprint_dirty_digest: dirty_digest
    }

    # A round starts each agent on a clean context: what it needs of the last is in its brief.
    attrs = if Keyword.get(opts, :fresh, false), do: Map.put(attrs, :conversation_id, nil), else: attrs

    platform = Keyword.get(opts, :platform)
    query = from r in Run, where: r.task_id == ^task.id and r.role_id == ^role.id

    query =
      if platform, do: where(query, [r], r.platform == ^platform), else: where(query, [r], is_nil(r.platform))

    case Repo.one(query) do
      %Run{} = existing ->
        existing
        |> Run.changeset(attrs)
        |> Repo.update()
        |> with_associations()

      nil ->
        %Run{task_id: task.id, role_id: role.id}
        |> Run.changeset(Map.put(attrs, :platform, platform))
        |> Repo.insert()
        |> with_associations()
    end
  end

  defp with_associations({:ok, %Run{} = run}) do
    {:ok, Repo.preload(run, [:task, :role])}
  end

  defp fingerprint(task, checkout_path) when is_binary(checkout_path) and checkout_path != "" do
    case Git.branch_fingerprint(Map.put(task, :checkout_path, checkout_path)) do
      %{head_sha: sha, dirty_digest: digest} -> {sha, digest}
      _other -> {nil, nil}
    end
  end

  defp fingerprint(_task, _checkout_path), do: {nil, nil}
end
