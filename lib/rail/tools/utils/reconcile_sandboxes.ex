defmodule Rail.Tools.Utils.ReconcileSandboxes do
  @moduledoc false

  import Ecto.Query
  import Rail.Tools.Utils.StopSandbox

  alias Rail.Pipeline
  alias Rail.Repo
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  @doc """
  Brings tasks' sandboxes in line with their pods: a sandbox whose pod is gone or failed is stopped, keeping its
  claim, and its processes hear why; one whose pod waits for room says so in its runs' logs, once each time why
  changes; a pod no live sandbox owns is deleted, unless it is young enough to be one a sandbox starting now has yet to
  record; and a pod that has run nothing for `Rail.sandbox_idle_minutes/0` is stopped. A cluster that cannot be listed
  changes nothing. Returns `:ok`.
  """
  def reconcile_sandboxes(now \\ DateTime.utc_now()) do
    # A pass's sandbox lasts the one run its pass waits on, and ends with it.
    live = Repo.all(from s in Sandbox, where: s.status in [:starting, :running])

    with {:ok, pods} <- KubeEngine.pods() do
      by_name = Map.new(pods, &{&1["metadata"]["name"], &1})
      owned = MapSet.new(live, & &1.container_id)

      for %{"metadata" => %{"name" => name} = metadata} <- pods,
          not MapSet.member?(owned, name),
          not young?(metadata, now),
          do: KubeEngine.delete(name)

      for %Sandbox{kind: :task} = sandbox <- live, do: in_line(sandbox, by_name[sandbox.container_id], now)
    end

    :ok
  end

  defp in_line(%Sandbox{} = sandbox, nil, _now), do: stop_sandbox(sandbox, "Its pod was gone.")

  defp in_line(%Sandbox{} = sandbox, pod, now) do
    case KubeEngine.pod_state(pod) do
      {:failed, why} ->
        stop_sandbox(sandbox, "Its pod failed: #{why}")

      {:waiting, why} when why != sandbox.note ->
        say_waiting(sandbox, why)

      _running_or_still_waiting ->
        if idle?(sandbox, now), do: stop_sandbox(sandbox), else: :ok
    end
  end

  defp say_waiting(%Sandbox{} = sandbox, why) do
    sandbox |> Sandbox.changeset(%{note: why}) |> Repo.update!()

    for %OsProcess{} = os_process <-
          Repo.all(from p in OsProcess, where: p.sandbox_id == ^sandbox.id and p.status in [:starting, :running]) do
      Pipeline.append_run_events(os_process.run_id, os_process.id, ["[rail] Its sandbox's pod is waiting: #{why}"])
      Phoenix.PubSub.broadcast(Rail.PubSub, "run:#{os_process.run_id}", {:run_changed, os_process.run_id})
    end

    :ok
  end

  defp young?(%{"creationTimestamp" => created}, now) do
    case DateTime.from_iso8601(created) do
      {:ok, at, _offset} -> DateTime.diff(now, at, :millisecond) < Rail.k8s_ready_ms()
      _unreadable -> false
    end
  end

  defp young?(_metadata, _now), do: false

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
