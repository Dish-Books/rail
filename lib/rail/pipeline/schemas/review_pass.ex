defmodule Rail.Pipeline.Schemas.ReviewPass do
  @moduledoc """
  One finished pass of a task's Review: its round, when it was saved, the commit it read and when the review finished on it.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project

  @primary_key {:id, UXID, autogenerate: true, prefix: "rvp"}
  schema "review_passes" do
    field :round, :integer
    field :saved_at, :utc_datetime_usec
    field :head, :string
    field :finished_at, :utc_datetime_usec

    belongs_to :project, Project
    belongs_to :task, Task

    timestamps()
  end
end
