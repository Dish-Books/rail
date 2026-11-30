defmodule Rail.Initiatives.Schemas.InitiativeProject do
  @moduledoc "One of the projects an initiative spans: its tickets may join the initiative."
  use Rail.Schema

  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Projects.Schemas.Project

  @primary_key {:id, UXID, autogenerate: true, prefix: "inp"}
  schema "initiative_projects" do
    belongs_to :initiative, Initiative
    belongs_to :project, Project

    timestamps()
  end
end
