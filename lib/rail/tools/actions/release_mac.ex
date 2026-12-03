defmodule Rail.Tools.Actions.ReleaseMac do
  @moduledoc false

  import Ecto.Query
  import Rail.Tools.Utils.AdmitSandboxes

  alias Rail.Repo
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Ends the Mac grants `os_process` took: their certificates stop letting anyone in, the task's processes on the Mac
  are stopped and its user kept for its next grant, and a command held for a Mac may start. Returns `:ok`, also when
  it held none.
  """
  def release_mac(%OsProcess{id: os_process_id}) do
    grants = Repo.all(from g in MacGrant, where: g.os_process_id == ^os_process_id and is_nil(g.released_at))

    if grants != [] do
      now = DateTime.utc_now()
      Repo.update_all(from(g in MacGrant, where: g.id in ^Enum.map(grants, & &1.id)), set: [released_at: now])

      for %MacGrant{} = grant <- grants,
          do: HostSocket.tell(grant.host_id, "stop", %{sandbox: grant.sandbox_id, grace_ms: 5_000})

      _admitted = admit_sandboxes()
    end

    :ok
  end
end
