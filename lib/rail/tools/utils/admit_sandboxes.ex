defmodule Rail.Tools.Utils.AdmitSandboxes do
  @moduledoc false

  import Ecto.Query
  import Rail.Tools.Utils.LaunchSandbox

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Starts every waiting process, oldest first, in its task's pod: the cluster schedules pods, so nothing of Rail's own
  holds one back. Two things do hold one: an agent turn on an account that is signed out, which would only start to
  fail, waits for someone to sign the account in; and an iOS or Android command waits for a Mac with that platform's
  simulator to be free, and starts with its grant's key in its pod.

  One pass at a time on this machine, so no row is started twice. It must run outside any transaction, so it sees only
  committed rows. `:own` names a row whose caller settles its own failure to start. Returns each row it tried to
  start, mapped to what `launch_sandbox/1` said.
  """
  def admit_sandboxes(opts \\ []) do
    own = Keyword.get(opts, :own)
    results = :global.trans({lock(), self()}, fn -> admit(own) end)
    Phoenix.PubSub.broadcast(Rail.PubSub, "sandboxes", :sandboxes_changed)
    results
  end

  # One lock for the whole machine. The suite scopes it to the caller: each test sees only its own rows, and a test
  # that waits for another's pass while holding a row lock that pass needs would hold both up.
  defp lock do
    case Application.get_env(:rail, :admission_lock, :machine) do
      # coveralls-ignore-next-line (production's; the suite runs with :caller)
      :machine -> :rail_sandbox_admission
      :caller -> {:rail_sandbox_admission, self()}
    end
  end

  defp admit(own) do
    waiting =
      Repo.all(
        from p in OsProcess,
          where: p.status == :waiting_for_resources,
          order_by: [asc: p.queued_at, asc: p.id],
          preload: [:backend, task: :project, run: :role]
      )

    results =
      for %OsProcess{} = os_process <- waiting,
          not held?(os_process),
          result = admit_one(os_process, own),
          into: %{},
          do: {os_process.id, result}

    results = Map.reject(results, fn {_id, result} -> result == :busy end)
    mark_waiting(Enum.find(waiting, &(&1.id == own)), results)
    results
  end

  defp held?(%OsProcess{kind: :agent, backend: %Backend{status: :signed_out}}), do: true
  defp held?(_os_process), do: false

  # A command for iOS or Android needs the Mac's simulators for as long as it runs: until a Mac is free, it waits.
  defp admit_one(%OsProcess{kind: kind, platform: platform} = os_process, own)
       when kind != :agent and platform in [:ios, :android] do
    minutes = div(Map.get(OsProcess.launch_spec(os_process), "timeout_ms", to_timeout(hour: 1)), 60_000) + 10

    case Tools.grant_mac(os_process, minutes: minutes) do
      {:ok, _grant, files} -> launch(os_process, own, files)
      {:error, :busy} -> :busy
      {:error, reason} -> launch_failed(os_process, own, "Could not lend it a Mac: #{reason}")
    end
  end

  defp admit_one(%OsProcess{} = os_process, own), do: launch(os_process, own, [])

  defp launch_failed(%OsProcess{} = os_process, own, error) do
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

  # A setup beside Plan's agent waits on its own: the run is the agent's, working or not.
  defp mark_waiting(%OsProcess{id: id, status: :waiting_for_resources, run: %Run{} = run} = os_process, results)
       when not is_map_key(results, id) do
    if OsProcess.beside_agent?(os_process),
      do: :ok,
      else: {:ok, _waiting} = Pipeline.update_run(run, %{status: :waiting_for_resources})
  end

  defp mark_waiting(_started_or_none, _results), do: :ok

  defp launch(%OsProcess{} = os_process, own, files) do
    beside? = OsProcess.beside_agent?(os_process)

    case launch_sandbox(os_process, files) do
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
        settle(os_process, "Could not start its sandbox: #{if is_binary(reason), do: reason, else: inspect(reason)}")
        {:error, reason}
    end
  end

  defp settle(%OsProcess{run_id: run_id} = os_process, error) do
    {:ok, _run} = Pipeline.run_finished(%{os_process | status: :failed}, %{exit_code: -1, error: error})
    Phoenix.PubSub.broadcast(Rail.PubSub, "run:#{run_id}", {:run_changed, run_id})
  end
end
