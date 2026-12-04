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
  are stopped and its user kept for its next grant, and a command held for a Mac may start. A grant another of the
  task's iOS or Android processes still runs on, as when iOS's and Android's CI share the Mac, passes to that process
  instead, and nothing on the Mac stops. Returns `:ok`, also when it held none.
  """
  def release_mac(%OsProcess{id: os_process_id}) do
    grants = Repo.all(from g in MacGrant, where: g.os_process_id == ^os_process_id and is_nil(g.released_at))
    released = Enum.reject(grants, &passed_on?(&1, os_process_id))

    if released != [] do
      now = DateTime.utc_now()
      Repo.update_all(from(g in MacGrant, where: g.id in ^Enum.map(released, & &1.id)), set: [released_at: now])

      for %MacGrant{} = grant <- released,
          do: HostSocket.tell(grant.host_id, "stop", %{sandbox: grant.sandbox_id, grace_ms: 5_000})

      _admitted = admit_sandboxes()
    end

    :ok
  end

  defp passed_on?(%MacGrant{task_id: task_id} = grant, os_process_id) do
    still_running =
      Repo.one(
        from p in OsProcess,
          where:
            p.task_id == ^task_id and p.id != ^os_process_id and p.status == :running and
              p.platform in [:ios, :android],
          order_by: [desc: p.started_at],
          limit: 1,
          select: p.id
      )

    case still_running do
      next_id when is_binary(next_id) ->
        {:ok, _passed} = grant |> Ecto.Changeset.change(os_process_id: next_id) |> Repo.update()
        true

      nil ->
        false
    end
  end
end
