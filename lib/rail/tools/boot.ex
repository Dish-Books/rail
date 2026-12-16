defmodule Rail.Tools.Boot do
  @moduledoc """
  Reconciles in-flight runs: at application boot, and every minute after through
  `Rail.Tools.Workers.ReconcileOsProcesses`.

  A process still alive with nobody following it gets a Follower, which resumes
  from what was already logged. A process that died unfollowed is settled here,
  its unlogged lines written to the run's log first. A process that has a
  Follower is left to it, alive or not: the Follower sees its own exit. One a
  Follower settled while this pass ran is left as it is.

  Browser sessions are reconciled on the same pass: a task's Chrome outlives
  Rail with its pod, so a tab whose task has moved on is closed here, and one a
  running pass is still using is reconnected to.
  """
  use Task, restart: :transient

  import Ecto.Query
  import Rail.Tools.Utils.AdmitSandboxes
  import Rail.Tools.Utils.NewEventState
  import Rail.Tools.Utils.ParseLine
  import Rail.Tools.Utils.ReconcileSandboxes

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools
  alias Rail.Tools.FollowerSupervisor
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  @default_starting_timeout_seconds 60

  @doc """
  Starts the Boot reconciliation task in the supervision tree, unless adoption on
  boot is turned off.
  """
  def start_link(opts \\ []) do
    if Rail.adopt_on_boot?() do
      Task.start_link(__MODULE__, :reconcile, [Keyword.put(opts, :boot, true)])
    else
      :ignore
    end
  end

  @doc """
  Adopts every in-flight os process, once the runs tables exist, then starts
  whatever waits, and brings tasks' sandboxes in line with their pods, stopping
  idle ones. With `boot: true`, a pass's pod that went down with the last BEAM is
  ended: nothing waits on it any more.
  """
  def reconcile(opts \\ []) do
    if Keyword.get(opts, :boot, false), do: end_orphaned_passes()

    adopted = adopt_live_os_processes(opts)
    _browsers = Tools.reconcile_browser_sessions(opts)
    _admitted = admit_sandboxes()
    reconcile_sandboxes()

    adopted

    # coveralls-ignore-start (defensive rescue on boot failure)
  rescue
    _error ->
      :ok
      # coveralls-ignore-stop
  end

  defp end_orphaned_passes do
    booted_at = Rail.booted_at()

    for %Sandbox{} = sandbox <-
          Repo.all(from s in Sandbox, where: s.kind == :pass and s.status != :ended and s.inserted_at < ^booted_at) do
      _deleted = KubeEngine.stop(sandbox)

      sandbox
      |> Sandbox.changeset(%{status: :ended, container_id: nil, token_hash: nil, ended_at: DateTime.utc_now()})
      |> Repo.update!()
    end
  end

  defp adopt_live_os_processes(opts) do
    timeout_seconds = Keyword.get(opts, :timeout_seconds, @default_starting_timeout_seconds)
    now = Keyword.get(opts, :now) || DateTime.utc_now()

    os_processes =
      Repo.all(
        from r in OsProcess,
          where: r.status in [:starting, :running],
          preload: [run: :role],
          order_by: [asc: r.started_at]
      )

    Enum.map(os_processes, fn os_process ->
      adopt_single_os_process(os_process, now, timeout_seconds, opts)
    end)
  end

  defp adopt_single_os_process(os_process, now, timeout_seconds, opts) do
    follower = Registry.lookup(Rail.Tools.FollowerRegistry, os_process.id)
    status = Repo.one(from p in OsProcess, where: p.id == ^os_process.id, select: p.status)

    cond do
      match?([{_pid, _value}], follower) ->
        [{pid, _value}] = follower
        {:already_following, os_process, pid}

      status not in [:starting, :running] ->
        {:already_settled, os_process}

      is_nil(os_process.sandbox_id) ->
        handle_starting_os_process(os_process, now, timeout_seconds)

      true ->
        adopt_sandbox(os_process, sandbox_live?(os_process), now, opts)
    end
  end

  defp sandbox_live?(%OsProcess{sandbox_id: sandbox_id}), do: Sandbox.live?(Repo.get!(Sandbox, sandbox_id))

  defp adopt_sandbox(os_process, true, _now, opts), do: handle_live_os_process(os_process, opts)

  defp adopt_sandbox(os_process, false, now, _opts), do: handle_dead_os_process(os_process, now)

  defp handle_starting_os_process(os_process, now, timeout_seconds) do
    started_at = os_process.started_at || os_process.inserted_at
    diff = DateTime.diff(now, started_at, :second)

    if diff > timeout_seconds do
      {:ok, updated_os_process} =
        os_process
        |> OsProcess.changeset(%{status: :finished, launch: nil})
        |> Repo.update()

      if os_process.run do
        error_msg = "Start timed out: it never reached a sandbox after #{diff}s"

        {:ok, _updated_run} =
          Pipeline.update_run(os_process.run, %{
            status: :finished,
            completed_at: now,
            exit_code: -1,
            error: error_msg
          })
      end

      {:failed_starting, updated_os_process}
    else
      {:still_starting, os_process}
    end
  end

  defp handle_live_os_process(os_process, _opts) do
    case FollowerSupervisor.start_follower(os_process) do
      {:ok, follower_pid} ->
        allow_sandbox(follower_pid)
        {:adopted_live, os_process, follower_pid}

      # coveralls-ignore-start (follower supervisor start failure)
      {:error, reason} ->
        {:error, os_process, reason}
        # coveralls-ignore-stop
    end
  end

  # coveralls-ignore-start (test sandbox fallback)
  defp allow_sandbox(pid) do
    if Code.ensure_loaded?(Ecto.Adapters.SQL.Sandbox) do
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), pid)
    end
  rescue
    _error -> :ok
  end

  # coveralls-ignore-stop

  defp handle_dead_os_process(os_process, now) do
    %Run{role: %Role{cli: cli}} = run = os_process.run

    event_state =
      Enum.reduce(
        Pipeline.list_run_events(run, os_process_id: os_process.id),
        new_event_state(if(OsProcess.command?(os_process), do: :command, else: cli),
          conversation_id: run.conversation_id
        ),
        &parse_line(&2, &1.line)
      )

    {exit_code, error} = settle_dead_exit(os_process, event_state)

    {:ok, updated_os_process} =
      os_process
      |> OsProcess.changeset(%{
        status: :adopted_dead,
        exit_code: exit_code,
        ended_at: now,
        ended_reason: :finished,
        launch: nil
      })
      |> Repo.update()

    conversation_id = event_state.conversation_id || run.conversation_id

    {:ok, updated_run} =
      Pipeline.update_run(run, %{
        status: :finished,
        completed_at: now,
        exit_code: exit_code,
        error: error,
        conversation_id: conversation_id
      })

    outcome = %{
      exit_code: exit_code,
      error: error,
      usage: event_state.usage,
      conversation_id: conversation_id,
      os_process: updated_os_process,
      run: updated_run
    }

    outcome =
      case {os_process.kind, Map.get(event_state, :usage_limit)} do
        {:agent, %{} = limit} -> Map.put(outcome, :usage_limit, limit)
        _no_limit -> outcome
      end

    Pipeline.run_finished(updated_os_process, outcome)
    :ok = Tools.release_mac(updated_os_process)
    Phoenix.PubSub.broadcast(Rail.PubSub, "run:#{run.id}", {:os_process_finished, updated_os_process, outcome})

    {:adopted_dead, updated_os_process}
  end

  defp settle_dead_exit(%OsProcess{kind: kind}, _event_state) when kind != :agent do
    {-1, "Ended while Rail was not watching it, without recording how it exited."}
  end

  defp settle_dead_exit(%OsProcess{}, %{result_error: error}) when is_binary(error) and error != "", do: {-1, error}
  defp settle_dead_exit(%OsProcess{}, %{saw_result: true}), do: {0, nil}

  defp settle_dead_exit(%OsProcess{id: id}, _event_state),
    do: {-1, "#{id} ended while Rail was not watching it, without reporting a result."}
end
