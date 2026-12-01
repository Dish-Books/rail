defmodule Rail.Tools.Utils.ReconcileSandboxes do
  @moduledoc false

  import Ecto.Query
  import Rail.Tools.Utils.StopSandbox

  alias Rail.Repo
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxHost

  @label "dev.railai.task-sandbox"

  @doc """
  Brings tasks' sandboxes in line with Docker: a sandbox whose container is gone is stopped, keeping its disk; a
  container no live sandbox owns is removed; and a container that has run nothing for `Rail.sandbox_idle_minutes/0` is
  stopped. A k8s host's pods are brought in line the same way, by their label. A Docker or a cluster that cannot be
  listed changes nothing of its own; a Mac's idle sandboxes are stopped the same way. Returns `:ok`.
  """
  def reconcile_sandboxes(now \\ DateTime.utc_now()) do
    with :docker <- Rail.sandbox_runtime() do
      # A pass's sandbox lasts the one run its pass waits on, and ends with it.
      live = Repo.all(from s in Sandbox, where: s.kind == :task and s.status in [:starting, :running])

      %{docker: docker, k8s: k8s, mac: mac} =
        Map.merge(%{docker: [], k8s: [], mac: []}, Enum.group_by(live, & &1.engine))

      with {:ok, containers} <- Docker.list_containers(@label), do: in_line(docker, containers, now)

      # A browser or Postgres whose sandbox has no container any more is in a namespace that is gone.
      with {:ok, sidecars} <- Docker.list_containers(Docker.sidecar_label()) do
        live_ids = Repo.all(from s in Sandbox, where: s.status in [:starting, :running], select: s.id)

        for %{"Id" => id, "Labels" => %{"dev.railai.sidecar" => sandbox_id}} <- sidecars,
            sandbox_id not in live_ids,
            do: Docker.remove_container(id, force: true)
      end

      in_cluster(k8s, now)

      # A Mac says itself when a sandbox's runner goes; Rail only stops the idle ones.
      for %Sandbox{} = sandbox <- mac, idle?(sandbox, now), do: stop_sandbox(sandbox)
    end

    :ok
  end

  defp in_line(docker, containers, now) do
    ours = Enum.filter(containers, &Map.has_key?(&1["Labels"] || %{}, @label))
    running = for %{"Id" => id, "State" => "running"} <- ours, into: MapSet.new(), do: id
    owned = MapSet.new(docker, & &1.container_id)

    for %{"Id" => id} <- ours, not MapSet.member?(owned, id), do: Docker.remove_container(id, force: true)

    for %Sandbox{} = sandbox <- docker do
      cond do
        not MapSet.member?(running, sandbox.container_id) -> gone(sandbox)
        idle?(sandbox, now) -> stop_sandbox(sandbox)
        true -> :ok
      end
    end
  end

  # Each k8s host's pods, read by their label. A pod no live sandbox owns goes, unless it is young enough to be one a
  # sandbox starting now has yet to record.
  defp in_cluster(live, now) do
    hosts =
      Repo.all(
        from h in SandboxHost,
          where: h.engine == :k8s and (is_nil(h.removed_at) or h.id in ^Enum.map(live, & &1.host_id))
      )

    for %SandboxHost{} = host <- hosts, {:ok, pods} <- [KubeEngine.pods(host)] do
      sandboxes = Enum.filter(live, &(&1.host_id == host.id))
      running = for pod <- pods, KubeEngine.running?(pod), into: MapSet.new(), do: pod["metadata"]["name"]
      owned = MapSet.new(sandboxes, & &1.container_id)

      for %{"metadata" => %{"name" => name} = metadata} <- pods,
          not MapSet.member?(owned, name),
          not young?(metadata, now),
          do: KubeEngine.delete(host, name)

      for %Sandbox{} = sandbox <- sandboxes do
        cond do
          not MapSet.member?(running, sandbox.container_id) -> gone(%{sandbox | host: host})
          idle?(sandbox, now) -> stop_sandbox(sandbox)
          true -> :ok
        end
      end
    end
  end

  defp young?(%{"creationTimestamp" => created}, now) do
    case DateTime.from_iso8601(created) do
      {:ok, at, _offset} -> DateTime.diff(now, at, :millisecond) < Rail.k8s_ready_ms()
      _unreadable -> false
    end
  end

  defp young?(_metadata, _now), do: false

  # Its processes' Followers see the container gone and settle them; what is left is only to say so.
  defp gone(%Sandbox{engine: :k8s} = sandbox) do
    _deleted = KubeEngine.stop(sandbox)
    stopped(sandbox)
  end

  defp gone(%Sandbox{container_id: id} = sandbox) do
    if is_binary(id), do: Docker.remove_container(id, force: true)
    stopped(sandbox)
  end

  defp stopped(%Sandbox{} = sandbox) do
    sandbox
    |> Sandbox.changeset(%{status: :stopped, container_id: nil, token_hash: nil, stopped_at: DateTime.utc_now()})
    |> Repo.update!()
  end

  defp idle?(%Sandbox{id: id} = sandbox, now) do
    {live, last_ended} =
      Repo.one(
        from p in OsProcess,
          where: p.sandbox_id == ^id,
          select: {p.id |> count() |> filter(p.status in [:waiting_for_resources, :starting, :running]), max(p.ended_at)}
      )

    since =
      [last_ended, sandbox.ready_at, sandbox.started_at] |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> now end)

    live == 0 and DateTime.diff(now, since, :second) >= Rail.sandbox_idle_minutes() * 60
  end
end
