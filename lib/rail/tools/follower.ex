defmodule Rail.Tools.Follower do
  @moduledoc """
  Follows one process in a task's sandbox: its output comes over the sandbox's socket (`Rail.Tools.RunnerSocket`),
  and the runner is told what is safe once it is in the run's log.

  A line still arriving is held here and counted as taken once every line before it is logged, so the runner sends on:
  a line longer than the runner's window, such as a screenshot a tool returned, would otherwise never finish. The
  runner keeps the whole stream on its disk, so a Follower that starts again still hears that line from its start.

  A Follower that crashes is restarted, and one can be started again for a process
  that lost its Follower some other way. Either picks up where the last left off:
  every batch written to the run's log records how far into the stream it reached,
  in the same transaction, and a Follower starting on a stream already partly
  written replays the lines before that point into its event state without logging
  them again.

  It is also what sees a Review subagent finish, and closes the browser that
  subagent drove: a tab left open for a round that is over is memory every other
  task's tabs share.

  An agent's turn is over once its result is in: a CLI still running a short
  grace later is stuck on something the agent left behind, and its sandbox is
  ended so the run settles.

  A Follower that starts on a process asks the runner for all of it again, and replays what was logged into its event
  state without logging it twice. A process whose sandbox stops before its runner says it exited settles with what
  the sandbox's pod last said.
  """
  use GenServer, restart: :transient

  import Ecto.Query
  import Rail.Tools.Utils.DecodeUtf8Lenient
  import Rail.Tools.Utils.EndSandbox
  import Rail.Tools.Utils.GetFollowerPid
  import Rail.Tools.Utils.NewEventState
  import Rail.Tools.Utils.ParseLine
  import Rail.Tools.Utils.ReadExecFiles
  import Rail.Tools.Utils.RejectToken

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools
  alias Rail.Tools.FollowerRegistry
  alias Rail.Tools.RunnerSocket
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Workers.SettleSandbox

  @default_tail_interval 120
  @default_batch_interval 250
  @sandbox_check_interval_ms 1_000
  @default_result_grace 10_000
  @err_tail_bytes 65_536

  defstruct [
    :os_process_id,
    :run_id,
    :task_id,
    :stream_path,
    :stopped_by_id,
    :checked_at,
    :event_state,
    :tail_interval_ms,
    :batch_interval_ms,
    :exit_code,
    :deadline_at,
    :result_grace_ms,
    :result_at,
    :sandbox_id,
    :conn,
    :exec,
    replay_until: 0,
    acked: 0,
    err: "",
    err_offset: 0,
    file_offset: 0,
    logged_offset: 0,
    saved_offset: 0,
    resumed?: false,
    stopped?: false,
    stop_reason: :stopped,
    timed_out?: false,
    oom_killed?: false,
    sandbox_lost?: false,
    ended_after_result?: false,
    partial_line: "",
    pending_events: []
  ]

  @doc """
  Starts a new Follower GenServer.

  `os_process` must carry its `run`, preloaded down to its `role` -- the run
  seeds the event state and the role's CLI says what stream format to parse.
  """
  def start_link({%OsProcess{} = os_process, opts}) when is_list(opts) do
    name = {:via, Registry, {FollowerRegistry, os_process.id}}
    GenServer.start_link(__MODULE__, {os_process, opts}, name: name)
  end

  @doc """
  Stops a running process and its follower.
  """
  def stop_os_process(%OsProcess{} = os_process, opts \\ []) do
    case get_follower_pid(os_process.id) do
      pid when is_pid(pid) ->
        try do
          GenServer.call(pid, {:stop_os_process, opts}, 10_000)
          # coveralls-ignore-start (fallback if follower crashes during stop_os_process)
        catch
          :exit, _reason ->
            fallback_stop_os_process(os_process, opts)
            # coveralls-ignore-stop
        end

      nil ->
        fallback_stop_os_process(os_process, opts)
    end
  end

  @impl true
  def init({%OsProcess{} = os_process, opts}) do
    %OsProcess{stream_path: stream_path, run: %Run{role: %Role{cli: cli}} = run} = os_process

    tail_interval_ms = Keyword.get(opts, :tail_interval_ms, @default_tail_interval)
    batch_interval_ms = Keyword.get(opts, :batch_interval_ms, @default_batch_interval)

    event_state =
      new_event_state(if(OsProcess.command?(os_process), do: :command, else: cli),
        conversation_id: run.conversation_id
      )

    state = %__MODULE__{
      os_process_id: os_process.id,
      run_id: run.id,
      task_id: run.task_id,
      stream_path: stream_path,
      sandbox_id: os_process.sandbox_id,
      event_state: event_state,
      deadline_at: os_process.deadline_at,
      result_grace_ms: Keyword.get(opts, :result_grace_ms, @default_result_grace),
      tail_interval_ms: tail_interval_ms,
      batch_interval_ms: batch_interval_ms
    }

    Process.send_after(self(), :tail_tick, tail_interval_ms)
    Process.send_after(self(), :batch_tick, batch_interval_ms)

    {:ok, state}
  end

  @impl true
  def handle_call({:stop_os_process, opts}, _from, state) do
    state |> sandbox() |> end_sandbox(opts)

    state = %{
      state
      | exit_code: -1,
        stopped?: true,
        stop_reason: Keyword.get(opts, :ended_reason, :stopped),
        stopped_by_id: Keyword.get(opts, :stopped_by_id)
    }

    {updated_os_process, final_state} = do_child_exit(state)
    {:stop, :normal, {:ok, updated_os_process}, final_state}
  end

  @impl true
  def handle_info(:tail_tick, %__MODULE__{resumed?: false} = state) do
    handle_info(:tail_tick, resume(state))
  end

  def handle_info(:tail_tick, %__MODULE__{} = state) do
    state |> follow_runner() |> note_result() |> check_alive() |> tick()
  end

  @impl true
  def handle_info(:batch_tick, state) do
    state = state |> flush_pending_events() |> ack_logged()
    Process.send_after(self(), :batch_tick, state.batch_interval_ms)
    {:noreply, state}
  end

  def handle_info({:runner_up, conn}, %__MODULE__{conn: conn} = state), do: {:noreply, state}
  def handle_info({:runner_up, _conn}, %__MODULE__{resumed?: false} = state), do: {:noreply, state}
  def handle_info({:runner_up, conn}, state), do: {:noreply, follow_runner(%{state | conn: nil}, conn)}

  def handle_info({:runner_down, _id}, state), do: {:noreply, %{state | conn: nil}}

  def handle_info({:DOWN, _ref, :process, conn, _reason}, %__MODULE__{conn: conn} = state),
    do: {:noreply, %{state | conn: nil}}

  def handle_info({:runner_started, _id, _pid}, state) do
    Repo.update_all(from(o in OsProcess, where: o.id == ^state.os_process_id), set: [launch: nil])
    {:noreply, %{state | exec: nil}}
  end

  def handle_info({:runner_data, _id, 1, offset, bytes}, state) do
    state |> take_output(offset, bytes) |> ack_logged() |> noreply()
  end

  def handle_info({:runner_data, id, 2, offset, bytes}, %__MODULE__{err_offset: err_offset} = state) do
    skip = min(max(err_offset - offset, 0), byte_size(bytes))
    err = state.err <> binary_part(bytes, skip, byte_size(bytes) - skip)
    err = binary_part(err, max(byte_size(err) - @err_tail_bytes, 0), min(byte_size(err), @err_tail_bytes))
    err_offset = max(err_offset, offset + byte_size(bytes))
    if state.conn, do: RunnerSocket.ack(state.conn, id, 2, err_offset)
    {:noreply, %{state | err: err, err_offset: err_offset}}
  end

  def handle_info({:runner_exit, _id, %{code: code, oom: oom?}}, state) do
    {_os_process, final_state} = do_child_exit(%{state | exit_code: code, oom_killed?: oom?})
    if final_state.conn, do: RunnerSocket.done(final_state.conn, final_state.os_process_id)
    {:stop, :normal, final_state}
  end

  def handle_info({:runner_lost, _id}, state) do
    {_os_process, final_state} =
      do_child_exit(%{state | exit_code: -1, sandbox_lost?: true, err: "The sandbox no longer had this command."})

    {:stop, :normal, final_state}
  end

  def handle_info({:runner_failed, _id, error}, state) do
    {_os_process, final_state} = do_child_exit(%{state | exit_code: -1, err: error})
    {:stop, :normal, final_state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  defp tick({alive?, updated_state}) do
    cond do
      alive? and past_deadline?(updated_state) ->
        updated_state |> sandbox() |> end_sandbox([])
        {_run, final_state} = do_child_exit(%{updated_state | timed_out?: true})
        {:stop, :normal, final_state}

      alive? and result_grace_over?(updated_state) ->
        updated_state |> sandbox() |> end_sandbox([])
        {_run, final_state} = do_child_exit(%{updated_state | ended_after_result?: true})
        {:stop, :normal, final_state}

      alive? ->
        Process.send_after(self(), :tail_tick, updated_state.tail_interval_ms)
        {:noreply, updated_state}

      true ->
        {_run, final_state} = do_child_exit(updated_state)
        {:stop, :normal, final_state}
    end
  end

  defp follow_runner(%__MODULE__{conn: conn} = state) when is_pid(conn), do: state

  defp follow_runner(%__MODULE__{} = state) do
    case RunnerSocket.whereis(state.sandbox_id) do
      conn when is_pid(conn) -> follow_runner(state, conn)
      nil -> state
    end
  end

  defp follow_runner(%__MODULE__{} = state, conn) do
    Process.monitor(conn)
    exec = read_exec_files(state.exec)
    RunnerSocket.follow(conn, state.os_process_id, self(), state.file_offset, state.err_offset, exec)
    %{state | conn: conn}
  end

  defp take_output(%__MODULE__{file_offset: taken} = state, offset, bytes) do
    skip = max(taken - offset, 0)

    if skip >= byte_size(bytes) do
      state
    else
      fresh = binary_part(bytes, skip, byte_size(bytes) - skip)
      take_lines(state, fresh, :binary.split(fresh, "\n", [:global]))
    end
  end

  defp take_lines(%__MODULE__{} = state, fresh, [_no_newline]) do
    %{state | file_offset: state.file_offset + byte_size(fresh), partial_line: state.partial_line <> fresh}
  end

  defp take_lines(%__MODULE__{file_offset: taken} = state, fresh, [first | rest]) do
    {rest, [partial]} = Enum.split(rest, length(rest) - 1)
    lines = [state.partial_line <> first | rest]

    {event_state, pending, _end} =
      Enum.reduce(lines, {state.event_state, state.pending_events, state.logged_offset}, fn line, {ev, pending, at} ->
        at = at + byte_size(line) + 1
        decoded = decode_utf8_lenient(line)
        {parse_line(ev, decoded), if(at > state.replay_until, do: [decoded | pending], else: pending), at}
      end)

    file_offset = taken + byte_size(fresh)

    %{
      state
      | file_offset: file_offset,
        logged_offset: file_offset - byte_size(partial),
        partial_line: partial,
        event_state: event_state,
        pending_events: pending
    }
  end

  defp ack_logged(%__MODULE__{conn: conn} = state) when is_pid(conn) do
    safe = if state.saved_offset >= state.logged_offset, do: state.file_offset, else: state.saved_offset

    if safe > state.acked do
      RunnerSocket.ack(conn, state.os_process_id, 1, safe)
      %{state | acked: safe}
    else
      state
    end
  end

  defp ack_logged(%__MODULE__{} = state), do: state

  defp past_deadline?(%__MODULE__{deadline_at: %DateTime{} = deadline_at}) do
    DateTime.compare(DateTime.utc_now(), deadline_at) != :lt
  end

  defp past_deadline?(%__MODULE__{}), do: false

  defp note_result(%__MODULE__{result_at: nil, event_state: %{saw_result: true}} = state) do
    %{state | result_at: System.monotonic_time(:millisecond)}
  end

  defp note_result(%__MODULE__{} = state), do: state

  defp result_grace_over?(%__MODULE__{result_at: result_at} = state) when is_integer(result_at) do
    System.monotonic_time(:millisecond) - result_at >= state.result_grace_ms
  end

  defp result_grace_over?(%__MODULE__{}), do: false

  defp process_incoming_lines(lines, state) do
    Enum.reduce(lines, {state.event_state, state.pending_events}, fn line, {ev_state, pending} ->
      {parse_line(ev_state, line), [line | pending]}
    end)
  end

  defp flush_pending_events(%__MODULE__{pending_events: [], logged_offset: logged, saved_offset: saved} = state)
       when logged <= saved do
    state
  end

  defp flush_pending_events(%__MODULE__{} = state) do
    {:ok, _entries} =
      Repo.transaction(fn ->
        entries = Pipeline.append_run_events(state.run_id, state.os_process_id, Enum.reverse(state.pending_events))

        Repo.update_all(from(o in OsProcess, where: o.id == ^state.os_process_id),
          set: [stream_offset: state.logged_offset]
        )

        entries
      end)

    %{state | pending_events: [], saved_offset: state.logged_offset}
  end

  defp resume(%__MODULE__{} = state) do
    {offset, launch} =
      Repo.one(from o in OsProcess, where: o.id == ^state.os_process_id, select: {o.stream_offset, o.launch}) ||
        {0, nil}

    %{
      state
      | resumed?: true,
        replay_until: offset || 0,
        saved_offset: offset || 0,
        exec: launch && Jason.decode!(launch)
    }
  end

  defp fallback_stop_os_process(os_process, opts) do
    end_sandbox(os_process, opts)

    {:ok, updated_os_process} =
      os_process
      |> OsProcess.changeset(%{
        status: :finished,
        ended_reason: Keyword.get(opts, :ended_reason, :stopped),
        ended_at: DateTime.utc_now(),
        stopped_by_id: Keyword.get(opts, :stopped_by_id),
        launch: nil
      })
      |> Repo.update()

    :ok = Tools.release_mac(updated_os_process)
    {:ok, updated_os_process}
  end

  defp check_alive(%__MODULE__{conn: conn} = state) when is_pid(conn), do: {true, state}

  defp check_alive(%__MODULE__{checked_at: checked_at} = state) when is_integer(checked_at) do
    if System.monotonic_time(:millisecond) - checked_at < @sandbox_check_interval_ms,
      do: {true, state},
      else: check_alive(%{state | checked_at: nil})
  end

  defp check_alive(%__MODULE__{} = state) do
    state = %{state | checked_at: System.monotonic_time(:millisecond)}

    case Repo.get(Sandbox, state.sandbox_id) do
      %Sandbox{} = sandbox ->
        if Sandbox.live?(sandbox),
          do: {true, state},
          else: {false, %{state | exit_code: -1, sandbox_lost?: true, err: sandbox.note || "Its sandbox's pod stopped."}}

      nil ->
        {false, %{state | exit_code: -1, sandbox_lost?: true, err: "Its sandbox is gone."}}
    end
  end

  defp sandbox(%__MODULE__{} = state), do: %OsProcess{id: state.os_process_id, sandbox_id: state.sandbox_id}

  defp do_child_exit(state) do
    state = ensure_resumed(state)

    final_lines = if state.partial_line == "", do: [], else: [state.partial_line]
    {event_state, pending_events} = process_incoming_lines(final_lines, state)
    flush_pending_events(%{state | pending_events: pending_events, logged_offset: state.file_offset})

    raw_stderr =
      state.err
      |> decode_utf8_lenient()
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    case Repo.get(OsProcess, state.os_process_id) do
      %OsProcess{status: status} = settled when status not in [:starting, :running] ->
        {settled, %{state | pending_events: [], event_state: event_state}}

      %OsProcess{} = os_process ->
        {exit_code, error} = settle_exit(state, os_process, event_state, raw_stderr)
        if Map.get(event_state, :authentication_failed, false), do: reject_turn_token(os_process)

        {:ok, updated_os_process} =
          os_process
          |> OsProcess.changeset(%{
            status: :finished,
            exit_code: exit_code,
            ended_at: DateTime.utc_now(),
            ended_reason: ended_reason(state, exit_code),
            stopped_by_id: state.stopped_by_id,
            launch: nil
          })
          |> Repo.update()

        updated_run = update_run(state.run_id, event_state)

        outcome =
          exit_code
          |> build_outcome(error, event_state, updated_os_process, updated_run)
          |> with_usage_limit(updated_os_process, event_state)

        Pipeline.run_finished(updated_os_process, outcome)
        :ok = Tools.release_mac(updated_os_process)
        :ok = SettleSandbox.enqueue(updated_os_process.sandbox_id)
        Phoenix.PubSub.broadcast(Rail.PubSub, "sandboxes", :sandboxes_changed)

        Phoenix.PubSub.broadcast(
          Rail.PubSub,
          "run:#{state.run_id}",
          {:os_process_finished, updated_os_process, outcome}
        )

        {updated_os_process, %{state | pending_events: [], event_state: event_state}}

      nil ->
        {nil, %{state | pending_events: [], event_state: event_state}}
    end
  end

  defp reject_turn_token(%OsProcess{} = os_process) do
    case Repo.preload(os_process, :backend) do
      %OsProcess{backend: %Backend{} = backend} -> reject_token(backend)
      # coveralls-ignore-next-line (every agent turn is placed on an account before it runs)
      %OsProcess{backend: nil} -> :ok
    end
  end

  defp settle_exit(%__MODULE__{timed_out?: true}, %OsProcess{}, _event_state, _raw_stderr) do
    {124, "Timed out, so it was stopped."}
  end

  defp settle_exit(%__MODULE__{oom_killed?: true}, %OsProcess{}, _event_state, _raw_stderr) do
    {137, "Killed: its node ran out of memory."}
  end

  defp settle_exit(%__MODULE__{ended_after_result?: true}, %OsProcess{}, event_state, raw_stderr) do
    error = compute_error(event_state.result_error, raw_stderr, nil)
    {compute_exit_code(nil, error, event_state.saw_result), error}
  end

  defp settle_exit(%__MODULE__{} = state, %OsProcess{kind: kind}, _event_state, _raw_stderr) when kind != :agent do
    exit_code = state.exit_code || -1
    {exit_code, compute_error(nil, "", if(state.stopped?, do: nil, else: exit_code))}
  end

  defp settle_exit(%__MODULE__{} = state, %OsProcess{}, event_state, raw_stderr) do
    error = compute_error(event_state.result_error, raw_stderr, reported_exit_code(state))
    {compute_exit_code(state.exit_code, error, event_state.saw_result), error}
  end

  defp ended_reason(%__MODULE__{stopped?: true, stop_reason: reason}, _exit_code), do: reason
  defp ended_reason(%__MODULE__{timed_out?: true}, _exit_code), do: :timed_out
  defp ended_reason(%__MODULE__{oom_killed?: true}, _exit_code), do: :out_of_memory
  defp ended_reason(%__MODULE__{sandbox_lost?: true}, _exit_code), do: :sandbox_lost
  defp ended_reason(%__MODULE__{}, 137), do: :killed
  defp ended_reason(%__MODULE__{}, _exit_code), do: :finished

  defp ensure_resumed(%__MODULE__{resumed?: false} = state), do: resume(state)
  defp ensure_resumed(%__MODULE__{} = state), do: state

  defp reported_exit_code(%__MODULE__{stopped?: true}), do: nil
  defp reported_exit_code(%__MODULE__{exit_code: exit_code}), do: exit_code

  @background_task "left a command running in the background and stopped, so the round ended before it read the result"

  defp compute_error(result_error, raw_stderr, exit_code) do
    raw_stderr = if abandoned?(raw_stderr), do: @background_task, else: raw_stderr

    cond do
      is_binary(result_error) and result_error != "" and raw_stderr != "" ->
        "#{result_error}\n#{raw_stderr}"

      is_binary(result_error) and result_error != "" ->
        result_error

      raw_stderr != "" ->
        raw_stderr

      is_integer(exit_code) and exit_code != 0 ->
        "Exited with code #{exit_code}"

      true ->
        nil
    end
  end

  defp abandoned?(raw_stderr) do
    String.contains?(raw_stderr, "background task") and String.contains?(raw_stderr, "terminating")
  end

  defp compute_exit_code(exit_code, error, saw_result) do
    cond do
      is_integer(exit_code) and is_nil(error) -> exit_code
      is_integer(exit_code) -> if exit_code == 0, do: 1, else: exit_code
      is_nil(error) and saw_result -> 0
      true -> -1
    end
  end

  defp update_run(run_id, event_state) do
    case {Pipeline.get_run(run_id), event_state.conversation_id} do
      {{:ok, %Run{conversation_id: nil} = run}, conversation_id} when is_binary(conversation_id) ->
        {:ok, updated_run} = Pipeline.update_run(run, %{conversation_id: conversation_id})
        updated_run

      {{:ok, %Run{} = run}, _already_set_or_unseen} ->
        run

      # coveralls-ignore-start (unreachable due to foreign key cascade delete)
      {{:error, :not_found}, _conversation_id} ->
        nil
        # coveralls-ignore-stop
    end
  end

  defp build_outcome(exit_code, error, event_state, updated_os_process, updated_run) do
    %{
      exit_code: exit_code,
      error: error,
      usage: event_state.usage,
      conversation_id: event_state.conversation_id || (updated_run && updated_run.conversation_id),
      os_process: updated_os_process,
      run: updated_run
    }
  end

  defp with_usage_limit(outcome, %OsProcess{kind: :agent, ended_reason: :finished}, %{usage_limit: %{} = limit}),
    do: Map.put(outcome, :usage_limit, limit)

  defp with_usage_limit(outcome, %OsProcess{}, _event_state), do: outcome

  defp noreply(state), do: {:noreply, state}
end
