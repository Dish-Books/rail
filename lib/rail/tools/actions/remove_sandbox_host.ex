defmodule Rail.Tools.Actions.RemoveSandboxHost do
  @moduledoc false

  alias Rail.Repo
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.SandboxHost

  @doc """
  Takes `host` off the list and drops its connection, so nothing more is placed there. Its row stays for the sandboxes
  that name it, and each of those is replaced on its next start. Returns `{:ok, host}`.
  """
  def remove_sandbox_host(_scope, %SandboxHost{} = host) do
    removed = host |> SandboxHost.remove_changeset() |> Repo.update!()
    HostSocket.disconnect(removed.id)
    Phoenix.PubSub.broadcast(Rail.PubSub, "sandbox_hosts", {:sandbox_host_changed, removed.id})
    {:ok, removed}
  end
end
