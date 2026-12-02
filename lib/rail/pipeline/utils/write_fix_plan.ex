defmodule Rail.Pipeline.Utils.WriteFixPlan do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @fields [
    :round,
    :head,
    :plan,
    :covered_keys,
    :covered_titles,
    :covered_comments,
    :record_demo,
    :title,
    :description,
    :design_changed,
    :base_conflicts,
    :version,
    :saved_at,
    :approved_by,
    :approved_at
  ]

  @doc """
  Saves `fix_plan`, as `read_fix_plan/1` reads it, as `task`'s fix plan in place of the one before, or deletes it for
  `nil`. Returns `:ok`.
  """
  def write_fix_plan(%Task{id: task_id, project_id: project_id}, nil) do
    Repo.delete_all(from f in FixPlan, where: f.task_id == ^task_id and f.project_id == ^project_id)
    :ok
  end

  def write_fix_plan(%Task{id: task_id, project_id: project_id}, %FixPlan{} = fix_plan) do
    attrs =
      fix_plan
      |> Map.take(@fields)
      |> Map.put(:findings, Enum.map(fix_plan.findings, &Map.from_struct/1))
      |> Map.put(:comments, Enum.map(fix_plan.comments, &Map.from_struct/1))

    {:ok, _saved} =
      %FixPlan{project_id: project_id, task_id: task_id}
      |> FixPlan.changeset(attrs)
      |> Repo.insert(on_conflict: {:replace_all_except, [:id, :inserted_at]}, conflict_target: [:task_id])

    :ok
  end
end
