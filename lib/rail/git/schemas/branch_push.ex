defmodule Rail.Git.Schemas.BranchPush do
  @moduledoc """
  A commit Rail pushed as a task's branch to `origin`. Together they are what Rail put there, which tells a branch that
  rewrote its own pushed history from one someone pushed to outside Rail.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project

  @primary_key {:id, UXID, autogenerate: true, prefix: "bps"}
  schema "branch_pushes" do
    field :branch, :string
    field :sha, :string

    belongs_to :project, Project
    belongs_to :task, Task

    timestamps()
  end

  @doc "Builds a changeset; `task_id` and `project_id` are set from the task pushed, never cast."
  def changeset(branch_push, attrs) do
    branch_push
    |> cast(attrs, [:branch, :sha])
    |> validate_required([:task_id, :project_id, :branch, :sha])
    |> foreign_key_constraint(:task_id)
  end
end
