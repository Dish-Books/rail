defmodule Rail.Pipeline.Schemas.StageOutput do
  @moduledoc """
  The markdown a custom stage's agent saved as the stage's output, at the stage's position in its issue's sequence.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project

  @primary_key {:id, UXID, autogenerate: true, prefix: "sto"}
  schema "stage_outputs" do
    field :position, :integer
    field :name, :string
    field :markdown, :string

    belongs_to :project, Project
    belongs_to :task, Task

    timestamps()
  end
end
