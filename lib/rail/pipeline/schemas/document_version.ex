defmodule Rail.Pipeline.Schemas.DocumentVersion do
  @moduledoc """
  One save that changed a task's ticket, plan, next round's plan or custom stage output, as it read then.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project

  @primary_key {:id, UXID, autogenerate: true, prefix: "dvr"}
  schema "document_versions" do
    field :target, Ecto.Enum, values: [:ticket, :plan, :fix_plan, :output]
    field :custom_stage, :string
    field :round, :integer
    field :text, :string
    field :fields, :map

    belongs_to :project, Project
    belongs_to :task, Task

    timestamps(updated_at: false)
  end

  @doc """
  Builds a version of `task`'s `target` from `attrs`.
  """
  def changeset(%Task{id: task_id, project_id: project_id}, attrs) do
    %__MODULE__{task_id: task_id, project_id: project_id}
    |> cast(attrs, [:target, :custom_stage, :round, :text, :fields])
    |> validate_required([:target])
  end

  @doc """
  The ticket a ticket version holds.
  """
  def build_ticket(%__MODULE__{target: :ticket, fields: fields}),
    do: %Round.Ticket{} |> cast(fields, [:title, :description, :priority, :estimate]) |> apply_changes()

  @doc """
  The next round's plan a fix plan version holds, with what its sheet is built from.
  """
  def build_fix_plan(%__MODULE__{target: :fix_plan, round: round, fields: fields}),
    do: %FixPlan{} |> FixPlan.changeset(Map.put(fields, "round", round)) |> apply_changes()
end
