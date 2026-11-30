defmodule RailWeb.Mcp.Tools.CreateInitiative do
  @moduledoc """
  Creates an initiative: a named group of tickets across cycles, spanning one or more projects whose tickets can join
  it. Tickets join it by name through create_issue and update_issue.
  """

  use Anubis.Server.Component, type: :tool

  import RailWeb.Utils.FindMcpProjects
  import RailWeb.Utils.McpErrorResponse
  import RailWeb.Utils.ReadMcpInitiative

  alias Anubis.Server.Response
  alias Rail.Initiatives
  alias RailWeb.Mcp.InitiativeJSON

  schema do
    field :name, {:required, :string}, description: "Unique among all initiatives."

    field :projects, {:required, {:list, :string}},
      description: "Each project's key or name, from list_projects: the projects whose tickets can join it."

    field :notes, :string, description: "Markdown."
    field :expected_on, :string, description: "The date it is expected done, as YYYY-MM-DD."
  end

  @impl true
  def execute(%{name: name, projects: keys} = params, %{assigns: %{current_scope: scope}} = frame) do
    attrs = %{name: name, notes: params[:notes] || "", expected_on: params[:expected_on]}

    with {:ok, projects} <- find_mcp_projects(scope, keys),
         {:ok, initiative} <- Initiatives.create_initiative(scope, projects, attrs),
         {:ok, assigns} <- read_mcp_initiative(scope, initiative.name) do
      {:reply, Response.json(Response.tool(), InitiativeJSON.show(assigns)), frame}
    else
      {:error, reason} -> {:reply, mcp_error_response(reason), frame}
    end
  end
end
