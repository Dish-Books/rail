defmodule RailWeb.Utils.ReadMcpInitiative do
  @moduledoc """
  Reads an initiative the way the MCP tools answer with it in full, for `RailWeb.Mcp.InitiativeJSON.show/1`.
  """

  alias Rail.Initiatives

  @doc """
  The initiative `name` names among those the person can open, with its tickets' owners loaded. An unknown name is
  `{:error, {:invalid, :initiative, detail}}`, and one gone since it was found `{:error, :initiative_not_found}`.
  """
  def read_mcp_initiative(scope, name) when is_binary(name) do
    with {:ok, found} <- Initiatives.find_initiative(scope, name) do
      case Initiatives.get_initiative(scope, found.id, preload: [:owner_user]) do
        {:ok, initiative} -> {:ok, %{initiative: initiative, today: Date.utc_today()}}
        {:error, :not_found} -> {:error, :initiative_not_found}
      end
    end
  end
end
