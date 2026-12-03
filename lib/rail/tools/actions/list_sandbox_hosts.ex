defmodule Rail.Tools.Actions.ListSandboxHosts do
  @moduledoc false

  import Ecto.Query

  alias Rail.Repo
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.SandboxHost

  @doc """
  Every Mac that lends its simulators and has not been removed, by name, each as `%{host: host, online?: online?}`:
  online while its control socket is connected.
  """
  def list_sandbox_hosts do
    from(h in SandboxHost, where: is_nil(h.removed_at), order_by: [asc: h.name])
    |> Repo.all()
    |> Enum.map(&%{host: &1, online?: is_pid(HostSocket.whereis(&1.id))})
  end
end
