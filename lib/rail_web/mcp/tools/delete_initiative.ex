defmodule RailWeb.Mcp.Tools.DeleteInitiative do
  @moduledoc """
  Deletes an initiative with its updates. Its tickets stay, in no initiative. Deleting one needs access to every project
  it spans.
  """

  use Anubis.Server.Component, type: :tool, annotations: %{destructiveHint: true}

  import RailWeb.Utils.McpErrorResponse

  alias Anubis.Server.Response
  alias Rail.Initiatives

  schema do
    field :initiative, {:required, :string}, description: "The initiative's name, from list_initiatives."
  end

  @impl true
  def execute(%{initiative: wanted}, %{assigns: %{current_scope: scope}} = frame) do
    with {:ok, initiative} <- Initiatives.find_initiative(scope, wanted),
         :ok <- Initiatives.delete_initiative(scope, initiative) do
      {:reply, Response.json(Response.tool(), %{deleted: initiative.name}), frame}
    else
      {:error, reason} -> {:reply, mcp_error_response(reason), frame}
    end
  end
end
