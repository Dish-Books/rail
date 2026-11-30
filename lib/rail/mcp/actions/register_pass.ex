defmodule Rail.Mcp.Actions.RegisterPass do
  @moduledoc false

  alias Rail.Mcp.PassRegistry
  alias Rail.Roles.Schemas.Role

  @doc """
  Makes `token` good, for as long as the calling process lives, for a pass of `role` that hands in its result through
  `submit_result`, which writes it at `result_path`. A pass whose run already has a token (triage, support, issue
  chat) keeps it, and gains the tool. Returns `:ok`.
  """
  def register_pass(token, %Role{id: role_id}, result_path) when is_binary(token) and is_binary(result_path) do
    hash = :crypto.hash(:sha256, token)
    {:ok, _owner} = Registry.register(PassRegistry, hash, %{role_id: role_id, result_path: result_path})
    :ok
  end
end
