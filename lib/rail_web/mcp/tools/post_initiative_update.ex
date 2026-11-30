defmodule RailWeb.Mcp.Tools.PostInitiativeUpdate do
  @moduledoc """
  Posts an update on an initiative's page, as you, with where it stands now: its percent done, the tickets Done since
  the last update, those in progress and those not started. Posting one needs access to every project it spans.
  """

  use Anubis.Server.Component, type: :tool

  import RailWeb.Utils.McpErrorResponse

  alias Anubis.Server.Response
  alias Rail.Initiatives

  schema do
    field :initiative, {:required, :string}, description: "The initiative's name, from list_initiatives."
  end

  @impl true
  def execute(%{initiative: wanted}, %{assigns: %{current_scope: scope}} = frame) do
    with {:ok, initiative} <- Initiatives.find_initiative(scope, wanted),
         {:ok, comment} <- Initiatives.create_update_brief(scope, initiative) do
      data = %{update: %{initiative: initiative.name, body: comment.body, posted_at: comment.inserted_at}}
      {:reply, Response.json(Response.tool(), data), frame}
    else
      {:error, reason} -> {:reply, mcp_error_response(reason), frame}
    end
  end
end
