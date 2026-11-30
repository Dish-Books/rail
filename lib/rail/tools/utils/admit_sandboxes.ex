defmodule Rail.Tools.Utils.AdmitSandboxes do
  @moduledoc false

  import Ecto.Query
  import Rail.Tools.Utils.LaunchSandbox
  import Rail.Tools.Utils.ReadSandboxHosts
  import Rail.Tools.Utils.StopSandbox

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Repo
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxHost

  require Logger

  @doc """
  Starts waiting sandboxes, oldest first, each on a host where it fits in what is unreserved. A command whose task has
  a sandbox goes to that sandbox's host; any other to the first host, Rail's own first, that is online, offers the
  sandbox's platform, has a slot and has its CPUs free. One that fits nowhere waits, and a younger one never starts
  ahead of it on a host it could have used, even when it would fit; a command for another host still does. An agent
  turn on an account that is signed out is passed over and keeps its place: it would only start to fail, so it waits
  for someone to sign the account in, and holds nobody behind it up meanwhile.

  Under Docker a command also needs its task's sandbox running. Where a host caps its sandboxes (`Rail.max_sandboxes/0`
  on Rail's own, the slots another reports), one whose task has none takes a free slot, an idle sandbox's if none is
  free, and otherwise waits.

  One pass at a time on this machine, so two never hand out the same CPU. It must
  run outside any transaction, so it sees only committed rows. `:own` names a row
  whose caller settles its own failure to start; left waiting, its run is marked
  waiting in the same pass, so a later one that starts it finds the run to flip.
  Returns each row it tried to start, mapped to what `launch_sandbox/1` said.
  """
  def admit_sandboxes(opts \\ []) do
    own = Keyword.get(opts, :own)
    results = :global.trans({:rail_sandbox_admission, self()}, fn -> admit(own) end)
    Phoenix.PubSub.broadcast(Rail.PubSub, "sandboxes", :sandboxes_changed)
    results
  end

  defp admit(own) do
    runtime = Rail.sandbox_runtime()
    # A host that is offline still counts for what a command could ever fit on: it may well come back.
    [rail | _others] = all = read_sandbox_hosts()
    hosts = Enum.filter(all, &(&1.placeable? and is_number(&1.cpus) and (runtime == :docker or &1.host == nil)))
    if not rail.online?, do: Logger.warning("Nothing was started on Rail's own host: #{inspect(rail.error)}")

    waiting =
      Repo.all(
        from p in OsProcess,
          where: p.status == :waiting_for_resources,
          order_by: [asc: p.queued_at, asc: p.id],
          preload: [:backend, task: :project, run: :role]
      )

    sandboxes =
      Map.new(
        Repo.all(from s in Sandbox, where: s.kind == :task and s.status != :ended, preload: :host),
        &{&1.task_id, &1}
      )

    free = Map.new(hosts, &{key(&1), &1.cpus - &1.reserved_cpus})
    online = hosts |> Enum.filter(& &1.online?) |> MapSet.new(&key/1)
    line = %{free: free, blocked: MapSet.new(), online: online}

    {_line, results} =
      Enum.reduce_while(waiting, {line, %{}}, &admit_next(&1, &2, candidates(&1, hosts, sandboxes, runtime), own))

    mark_waiting(Enum.find(waiting, &(&1.id == own)), results)
    results
  end

  # Where a command may go: its task's sandbox's host while that is not removed, else every host offering its platform.
  defp candidates(%OsProcess{} = os_process, hosts, sandboxes, :docker) do
    case sandboxes[os_process.task_id] do
      %Sandbox{host: %SandboxHost{removed_at: %DateTime{}}, platform: platform} ->
        Enum.filter(hosts, &(platform in &1.platforms))

      %Sandbox{host_id: host_id} ->
        Enum.filter(hosts, &(key(&1) == (host_id || :rail)))

      nil ->
        Enum.filter(hosts, &(:web in &1.platforms))
    end
  end

  defp candidates(%OsProcess{}, hosts, _sandboxes, :local), do: Enum.filter(hosts, &(&1.host == nil))

  defp admit_next(%OsProcess{} = os_process, {line, results}, candidates, own) do
    open = Enum.filter(candidates, &(MapSet.member?(line.online, key(&1)) and not MapSet.member?(line.blocked, key(&1))))
    largest = candidates |> Enum.map(& &1.cpus) |> Enum.max(fn -> nil end)

    cond do
      held?(os_process) or candidates == [] ->
        {:cont, {line, results}}

      os_process.reserved_cpus > largest ->
        {:cont, {line, Map.put(results, os_process.id, refuse(os_process, largest, own))}}

      true ->
        case place(os_process, open, line.free) do
          {:ok, host} ->
            result = launch(os_process, host, own)
            line = %{line | free: taken(line.free, key(host), os_process, result)}
            {:cont, {line, Map.put(results, os_process.id, result)}}

          :wait ->
            line = %{line | blocked: Enum.reduce(open, line.blocked, &MapSet.put(&2, key(&1)))}
            if MapSet.subset?(line.online, line.blocked), do: {:halt, {line, results}}, else: {:cont, {line, results}}
        end
    end
  end

  # The first host it fits on, with a slot for its sandbox.
  defp place(%OsProcess{} = os_process, open, free) do
    Enum.reduce_while(open, :wait, fn host, :wait ->
      if OsProcess.short_of(os_process, %{cpus: free[key(host)]}) == 0 and
           slot(Rail.sandbox_runtime(), os_process, host) == :ok,
         do: {:halt, {:ok, host}},
         else: {:cont, :wait}
    end)
  end

  defp slot(:local, %OsProcess{}, _host), do: :ok

  # Read now, not from the pass's start: a sandbox this pass already started takes its slot.
  defp slot(:docker, %OsProcess{task_id: task_id}, host) do
    live =
      case host.host do
        %SandboxHost{id: host_id} ->
          Repo.all(
            from s in Sandbox, where: s.kind == :task and s.status in [:starting, :running] and s.host_id == ^host_id
          )

        nil ->
          Repo.all(from s in Sandbox, where: s.kind == :task and s.status in [:starting, :running] and is_nil(s.host_id))
      end

    case Enum.find(live, &(&1.task_id == task_id)) do
      %Sandbox{} ->
        :ok

      nil ->
        free_slot(host.slots, live)
    end
  end

  # A host at its limit gives up the compute of an idle sandbox, the one started longest ago, for this one.
  defp free_slot(max, live) do
    if is_nil(max) or length(live) < max do
      :ok
    else
      case live |> Enum.reject(&busy?/1) |> Enum.min_by(&(&1.ready_at || &1.started_at), DateTime, fn -> nil end) do
        %Sandbox{} = idle ->
          stop_sandbox(idle)
          :ok

        nil ->
          :full
      end
    end
  end

  defp busy?(%Sandbox{id: id}) do
    Repo.exists?(from p in OsProcess, where: p.sandbox_id == ^id and p.status in [:starting, :running])
  end

  defp held?(%OsProcess{kind: :agent, backend: %Backend{status: :signed_out}}), do: true
  defp held?(_os_process), do: false

  # A setup beside Plan's agent waits on its own: the run is the agent's, working or not.
  defp mark_waiting(%OsProcess{id: id, status: :waiting_for_resources, run: %Run{} = run} = os_process, results)
       when not is_map_key(results, id) do
    if OsProcess.beside_agent?(os_process),
      do: :ok,
      else: {:ok, _waiting} = Pipeline.update_run(run, %{status: :waiting_for_resources})
  end

  defp mark_waiting(_started_or_none, _results), do: :ok

  defp launch(%OsProcess{} = os_process, host, own) do
    beside? = OsProcess.beside_agent?(os_process)

    case launch_sandbox(os_process, %{cpus: host.cpus, host: host.host}) do
      {:ok, _started} = launched when beside? ->
        launched

      {:ok, %OsProcess{run: %Run{status: :waiting_for_resources} = run}} = launched ->
        {:ok, _running} = Pipeline.update_run(run, %{status: :running})
        Phoenix.PubSub.broadcast(Rail.PubSub, "run:#{run.id}", {:run_changed, run.id})
        launched

      {:ok, _os_process} = launched ->
        launched

      {:error, reason} when os_process.id == own ->
        {:error, reason}

      {:error, reason} ->
        settle(os_process, "Could not start its sandbox: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Possible only when headroom was raised after the role or the project was saved,
  # and a reservation that can never fit would otherwise hold the line forever.
  defp refuse(%OsProcess{} = os_process, largest, own) do
    error =
      "It needs #{os_process.reserved_cpus} CPUs, and no host it could run on has more than #{largest} CPUs to reserve, " <>
        "so it could never start."

    failed =
      os_process
      |> OsProcess.changeset(%{
        status: :failed,
        ended_reason: :failed_to_start,
        ended_at: DateTime.utc_now(),
        exit_code: -1,
        launch: nil
      })
      |> Repo.update!()

    if os_process.id != own, do: settle(failed, error)

    {:error, error}
  end

  defp settle(%OsProcess{run_id: run_id} = os_process, error) do
    {:ok, _run} = Pipeline.run_finished(%{os_process | status: :failed}, %{exit_code: -1, error: error})
    Phoenix.PubSub.broadcast(Rail.PubSub, "run:#{run_id}", {:run_changed, run_id})
  end

  # A process that started, or failed after starting, holds its reservation.
  defp taken(free, key, %OsProcess{id: id} = os_process, result) do
    if match?({:ok, _started}, result) or Repo.get!(OsProcess, id).status == :running,
      do: Map.update!(free, key, &(&1 - os_process.reserved_cpus)),
      else: free
  end

  defp key(%{host: nil}), do: :rail
  defp key(%{host: %SandboxHost{id: id}}), do: id
end
