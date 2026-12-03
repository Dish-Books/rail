defmodule Rail.Pipeline.Schemas.Report do
  @moduledoc """
  What the engineer, QA, the code reviewer or CodeRabbit said about the round a task is in, one per role.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project

  @roles [:engineer, :qa, :qa_ios, :qa_android, :review, :coderabbit]

  @primary_key {:id, UXID, autogenerate: true, prefix: "trp"}
  schema "task_reports" do
    field :role, Ecto.Enum, values: @roles
    field :body, :string

    belongs_to :project, Project
    belongs_to :task, Task

    timestamps()
  end

  @doc "The roles that report, in the order they work."
  def roles, do: @roles
end
