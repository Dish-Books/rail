defmodule RailWeb.Mcp.Tools.UpdateInitiative do
  @moduledoc """
  Changes an initiative. Send only the fields to change. Changing one needs access to every project it spans.
  """

  use Anubis.Server.Component, type: :tool

  import RailWeb.Utils.FindMcpProjects
  import RailWeb.Utils.McpErrorResponse
  import RailWeb.Utils.ReadMcpInitiative

  alias Anubis.Server.Response
  alias Rail.Initiatives
  alias RailWeb.Mcp.InitiativeJSON

  # No defaults, so a field Claude leaves out is never sent as a change.
  schema do
    field :initiative, {:required, :string}, description: "The initiative's name as it is now, from list_initiatives."
    field :name, :string, description: "A new name."
    field :notes, :string, description: "Markdown. Replaces all of the notes."
    field :expected_on, :string, description: "The date it is expected done, as YYYY-MM-DD, or empty for none."

    field :projects, {:list, :string},
      description:
        "Every project it spans, by key or name, replacing the list. Tickets of a project left out leave the initiative."
  end

  @impl true
  def execute(%{initiative: wanted} = params, %{assigns: %{current_scope: scope}} = frame) do
    # A field sent as null is left out, as the description says, rather than cleared.
    params = Map.reject(params, fn {_field, value} -> is_nil(value) end)
    attrs = Map.take(params, [:name, :notes, :expected_on])

    # Every input is read before anything is written, so a bad project key changes nothing.
    with {:ok, initiative} <- Initiatives.find_initiative(scope, wanted),
         {:ok, projects} <- find_projects(scope, params[:projects]),
         {:ok, initiative} <- update(scope, initiative, attrs),
         {:ok, initiative} <- set_projects(scope, initiative, projects),
         {:ok, assigns} <- read_mcp_initiative(scope, initiative.name) do
      {:reply, Response.json(Response.tool(), InitiativeJSON.show(assigns)), frame}
    else
      {:error, reason} -> {:reply, mcp_error_response(reason), frame}
    end
  end

  defp find_projects(_scope, nil), do: {:ok, nil}
  defp find_projects(_scope, []), do: {:error, {:invalid, :projects, "must name at least one project"}}
  defp find_projects(scope, keys), do: find_mcp_projects(scope, keys)

  defp update(_scope, initiative, attrs) when attrs == %{}, do: {:ok, initiative}
  defp update(scope, initiative, attrs), do: Initiatives.update_initiative(scope, initiative, attrs)

  defp set_projects(_scope, initiative, nil), do: {:ok, initiative}
  defp set_projects(scope, initiative, projects), do: Initiatives.set_initiative_projects(scope, initiative, projects)
end
