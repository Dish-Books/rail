defmodule Rail.Pipeline.Schemas.QaChecklist do
  @moduledoc """
  What a QA pass said it would check, one per task and platform.

  It is written once, before the browser is opened, and each row is marked as the
  pass reaches it. That gives the human watching something better than a spinner:
  the shape of the pass is visible from the first minute, and a pass that stops
  half way says which rows it never got to rather than leaving them to be guessed
  at.

  Like the verdict, it belongs to one pass. The next pass replaces all of it, and
  it goes when the task is cleaned up. The findings are what survives, and they
  name the check they came out of.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.QaCheck
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project

  @primary_key {:id, UXID, autogenerate: true, prefix: "qcl"}
  schema "qa_checklists" do
    field :platform, Ecto.Enum, values: [:web, :ios, :android], default: :web

    embeds_many :checks, QaCheck, on_replace: :delete

    belongs_to :project, Project
    belongs_to :task, Task

    timestamps()
  end

  @doc """
  Builds a checklist from what was handed in, refusing one that checks nothing.
  """
  def changeset(qa_checklist, attrs) do
    qa_checklist
    |> cast(attrs, [])
    |> cast_embed(:checks)
    |> validate_listed()
    |> validate_distinct()
  end

  @doc """
  How far through the pass is: how many rows have been run, out of how many.
  """
  def progress(%__MODULE__{checks: checks}), do: {Enum.count(checks, &QaCheck.run?/1), length(checks)}

  defp validate_listed(changeset) do
    case get_field(changeset, :checks) do
      [] -> add_error(changeset, :checks, "a checklist needs at least one check")
      _listed -> changeset
    end
  end

  defp validate_distinct(changeset) do
    keys = changeset |> get_field(:checks) |> Enum.map(& &1.key)

    if length(Enum.uniq(keys)) == length(keys) do
      changeset
    else
      add_error(changeset, :checks, "every check needs its own key")
    end
  end
end
