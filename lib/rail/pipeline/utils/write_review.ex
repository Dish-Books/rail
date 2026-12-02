defmodule Rail.Pipeline.Utils.WriteReview do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.ReviewPass
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Saves `passes`, as `read_review/1` reads them, as `task`'s Review passes in place of those before, and returns `:ok`.
  """
  def write_review(%Task{id: task_id, project_id: project_id}, passes) do
    now = DateTime.utc_now()
    rounds = Enum.map(passes, & &1.round)

    rows =
      for pass <- passes,
          do:
            pass
            |> Map.take([:round, :saved_at, :head, :finished_at])
            |> Map.merge(%{
              id: UXID.generate!(prefix: "rvp"),
              project_id: project_id,
              task_id: task_id,
              inserted_at: now,
              updated_at: now
            })

    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.delete_all(
          from p in ReviewPass,
            where: p.task_id == ^task_id and p.project_id == ^project_id and p.round not in ^rounds
        )

        Repo.insert_all(ReviewPass, rows,
          on_conflict: {:replace, [:saved_at, :head, :finished_at, :updated_at]},
          conflict_target: [:task_id, :round]
        )

        :ok
      end)

    :ok
  end
end
