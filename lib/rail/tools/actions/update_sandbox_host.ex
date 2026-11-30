defmodule Rail.Tools.Actions.UpdateSandboxHost do
  @moduledoc false

  alias Rail.Repo
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.SandboxHost

  @doc """
  Changes what an admin may change on `host`. A host whose way in changed is dropped, to connect again that way.
  Returns `{:ok, host}` or `{:error, changeset}`.
  """
  def update_sandbox_host(_scope, %SandboxHost{removed_at: nil} = host, attrs) do
    changeset = SandboxHost.changeset(host, attrs)

    with {:ok, updated} <- Repo.update(changeset) do
      if Map.has_key?(changeset.changes, :connection) or Map.has_key?(changeset.changes, :access_client_id),
        do: HostSocket.disconnect(updated.id)

      Phoenix.PubSub.broadcast(Rail.PubSub, "sandbox_hosts", {:sandbox_host_changed, updated.id})
      {:ok, updated}
    end
  end
end
