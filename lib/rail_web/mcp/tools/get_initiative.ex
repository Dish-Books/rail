defmodule RailWeb.Mcp.Tools.GetInitiative do
  @moduledoc """
  Reads an initiative in full: the projects it spans, its notes, progress and expected date, each ticket in it with its
  status, and its newest updates.
  """

  use Anubis.Server.Component, type: :tool, annotations: %{readOnlyHint: true}

  import RailWeb.Utils.McpErrorResponse
  import RailWeb.Utils.ReadMcpInitiative

  alias Anubis.Server.Response
  alias RailWeb.Mcp.InitiativeJSON

  schema do
    field :initiative, {:required, :string}, description: "The initiative's name, from list_initiatives."
  end

  @impl true
  def execute(%{initiative: name}, %{assigns: %{current_scope: scope}} = frame) do
    case read_mcp_initiative(scope, name) do
      {:ok, assigns} -> {:reply, Response.json(Response.tool(), InitiativeJSON.show(assigns)), frame}
      {:error, reason} -> {:reply, mcp_error_response(reason), frame}
    end
  end
end
