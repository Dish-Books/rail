defmodule Rail.Pipeline.Actions.ReadReview do
  @moduledoc """
  Reads the finished passes of a task's Review, whose number is what numbers the rounds.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.ReviewPass
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Returns `task`'s finished passes, oldest first, each `%{round:, saved_at:, head:, finished_at:}`; `head` is
  the commit the pass read and `finished_at` when the review was finished on it.
  """
  def read_review(%Task{id: task_id, project_id: project_id}) do
    Repo.all(
      from p in ReviewPass,
        where: p.task_id == ^task_id and p.project_id == ^project_id,
        order_by: [asc: p.round],
        select: map(p, [:round, :saved_at, :head, :finished_at])
    )
  end
end
