defmodule Rail.Tools.Actions.ResetSandboxHostToken do
  @moduledoc false

  alias Rail.Repo
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.SandboxHost

  @doc """
  Gives `host` a new control token in place of its old one, and drops the connection the old one opened. Returns
  `{:ok, %{host, token}}`, the token shown once. A k8s host has no control socket to open, so no token:
  `{:error, :no_control_socket}`.
  """
  def reset_sandbox_host_token(_scope, %SandboxHost{engine: :k8s}), do: {:error, :no_control_socket}

  def reset_sandbox_host_token(_scope, %SandboxHost{removed_at: nil} = host) do
    token = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    updated = host |> SandboxHost.token_changeset(token) |> Repo.update!()
    HostSocket.disconnect(updated.id)
    Phoenix.PubSub.broadcast(Rail.PubSub, "sandbox_hosts", {:sandbox_host_changed, updated.id})
    {:ok, %{host: updated, token: token}}
  end
end
