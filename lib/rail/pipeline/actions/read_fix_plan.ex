defmodule Rail.Pipeline.Actions.ReadFixPlan do
  @moduledoc """
  Reads the fix plan of a task's latest fix round.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Returns `task`'s fix plan, or `nil` when no Send has started one.
  """
  def read_fix_plan(%Task{id: task_id, project_id: project_id}) do
    Repo.one(from f in FixPlan, where: f.task_id == ^task_id and f.project_id == ^project_id)
  end
end
