defmodule Rail.Tools.Utils.ReadSandboxHosts do
  @moduledoc false

  import Ecto.Query

  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.HostSocket
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxHost
  alias Rail.Types.Cpus

  @doc """
  Every host as placement and the Hosts tab see it now, Rail's own first, then the rest not removed by name. Each is
  `%{host, platforms, online?, placeable?, cpus, reserved_cpus, memory_gb, reserved_memory_gb, used_memory_gb, slots,
  live, error}`:
  `host` is nil for Rail's own; `cpus` and `memory_gb` are what sandboxes there may use, nil when unknown; `slots`
  how many may run at once, nil for no cap; `live` its sandboxes that have compute now. A k8s host is online while
  its cluster answers, with what its node pool allocates; `error` says why it does not.
  """
  def read_sandbox_hosts do
    reserved =
      from(p in OsProcess,
        left_join: s in Sandbox,
        on: s.id == p.sandbox_id,
        where: p.status in [:starting, :running],
        group_by: s.host_id,
        select: {s.host_id, {type(coalesce(sum(p.reserved_cpus), 0), Cpus), coalesce(sum(p.reserved_memory_gb), 0)}}
      )
      |> Repo.all()
      |> Map.new()

    live =
      from(s in Sandbox, where: s.kind == :task and s.status in [:starting, :running])
      |> Repo.all()
      |> Enum.group_by(& &1.host_id)

    hosts = Repo.all(from h in SandboxHost, where: is_nil(h.removed_at), order_by: [asc: h.name, asc: h.id])

    [rail(reserved, live) | Enum.map(hosts, &host(&1, reserved, live))]
  end

  defp rail(reserved, live) do
    base = %{
      host: nil,
      platforms: [:web],
      placeable?: true,
      reserved_cpus: reserved |> Map.get(nil, {0, 0}) |> elem(0),
      reserved_memory_gb: reserved |> Map.get(nil, {0, 0}) |> elem(1),
      slots: Rail.max_sandboxes(),
      live: Map.get(live, nil, [])
    }

    case Tools.get_sandbox_capacity() do
      {:ok, capacity} ->
        Map.merge(base, %{
          online?: true,
          cpus: capacity.cpus,
          memory_gb: capacity.memory_gb,
          used_memory_gb: capacity.used_memory_gb,
          error: nil
        })

      {:error, reason} ->
        Map.merge(base, %{online?: false, cpus: nil, memory_gb: nil, used_memory_gb: nil, error: reason})
    end
  end

  defp host(%SandboxHost{engine: :k8s, id: id} = host, reserved, live) do
    {online?, host, error} =
      case KubeEngine.capacity(host) do
        {:ok, host} -> {true, host, nil}
        {:error, reason} -> {false, host, reason}
      end

    reported = host.reported

    %{
      host: host,
      platforms: host.platforms,
      online?: online?,
      placeable?: SandboxHost.placeable?(host),
      cpus: reported["cpus"],
      reserved_cpus: reserved |> Map.get(id, {0, 0}) |> elem(0),
      memory_gb: reported["memory_gb"],
      reserved_memory_gb: reserved |> Map.get(id, {0, 0}) |> elem(1),
      used_memory_gb: nil,
      slots: nil,
      live: Map.get(live, id, []),
      error: error
    }
  end

  defp host(%SandboxHost{id: id, reported: reported} = host, reserved, live) do
    %{
      host: host,
      platforms: host.platforms,
      online?: is_pid(HostSocket.whereis(id)),
      placeable?: SandboxHost.placeable?(host),
      cpus: reported["cpus"],
      reserved_cpus: reserved |> Map.get(id, {0, 0}) |> elem(0),
      memory_gb: reported["memory_gb"],
      reserved_memory_gb: reserved |> Map.get(id, {0, 0}) |> elem(1),
      used_memory_gb: nil,
      slots: reported["slots"],
      live: Map.get(live, id, []),
      error: nil
    }
  end
end
