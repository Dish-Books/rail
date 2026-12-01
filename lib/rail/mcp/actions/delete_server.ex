defmodule Rail.Mcp.Actions.DeleteServer do
  @moduledoc false

  alias Rail.Mcp.Schemas.McpServer
  alias Rail.Repo

  def delete_server(_scope, %McpServer{} = server) do
    Repo.delete(server)
  end
end
