defmodule Rail.Tools.Actions.StartOsProcess do
  @moduledoc false

  import Ecto.Query
  import Rail.Tools.Utils.PlaceOnAccount

  alias Rail.Mcp
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Starts a detached CLI runner for a run in a sandbox of its own, records the
  row, starts its Follower, and settles the dispatch either way.

  The turn runs on the account its conversation lives on, or the one with the
  most usage to spare. When every account it could go to is used up, it waits
  for usage. A sandbox holds what the run's role reserves; when the machine lacks
  that, the row waits in line. Either way the run reads as waiting and starts on
  its own.

  Everything the spawn needs is derived from the run: the CLI and model from its
  role, the executable and config directory from the account it is placed on,
  and the working directory and stream path from its task. `argv` is arguments only. Nothing is wired in for
  the exit: `run_finished/3` works from the row the spawn writes.

  The run's pending answer is already in `argv`, so it comes off the run before the sandbox is asked for, and goes
  back only when the turn could not start. A caller that dies while the sandbox starts leaves no answer behind for a
  later turn to be sent in place of its brief.

  A spawn is a spawn whether it carries a stage's work or a message the human
  just typed, so nothing here asks which it was and nothing here touches the
  task. Returns `{:ok, os_process}` with its `:run` and `:task` loaded, running or
  waiting, or
  `{:error, {:spawn_failed, reason, run}}` with the reason recorded on the run.

  Returns `{:error, :dispatch_disabled}` when dispatch is switched off. This is
  the one gate on invoking an agent CLI, so
  it sits here rather than at each of the places that decide to: Rail still moves
  tasks, records runs and renders everything, it just never spawns.
  """
  def start_os_process(%Run{} = run, argv) do
    if dispatch_disabled?() do
      {:error, :dispatch_disabled}
    else
      spawn_os_process(run, argv)
    end
  end

  defp dispatch_disabled?, do: Application.get_env(:rail, :no_dispatch, false)

  defp spawn_os_process(%Run{} = run, argv) do
    run = Repo.preload(run, [:role, task: :project])
    %Run{task: %Task{} = task, role: %Role{}} = run

    stream_path = Path.join([task.scratch_path, "streams", "#{run.id}.ndjson"])
    {token, token_hash} = Mcp.issue_run_token()
    os_process = insert_os_process(run, stream_path, token_hash)
    :ok = take_answer(run)

    case place_on_account(os_process, run, argv, token) do
      {:ok, os_process} -> finalize(task, run, os_process)
      {:waiting, os_process} -> finalize(task, %{run | status: :waiting_for_resources}, os_process)
      {:waiting_for_usage, os_process, _resets_at} -> finalize(task, %{run | status: :waiting_for_usage}, os_process)
      {:error, reason} -> fail(run, reason, Repo.get!(OsProcess, os_process.id))
    end
  end

  defp finalize(task, run, os_process) do
    {:ok, run} = Pipeline.update_run(run, %{pending_answer: nil, error: nil})

    {:ok, %{os_process | run: run, task: task}}
  end

  defp fail(run, reason, %OsProcess{status: :failed, ended_reason: :failed_to_start} = os_process) do
    error = if is_binary(reason), do: reason, else: "Could not start its sandbox: #{inspect(reason)}"
    {:ok, _settled} = Pipeline.run_finished(os_process, %{exit_code: -1, error: error})
    Phoenix.PubSub.broadcast(Rail.PubSub, "run:#{run.id}", {:run_changed, run.id})
    fail(run, reason, nil)
  end

  defp fail(run, reason, _started_or_settled) do
    {:ok, current} = Pipeline.get_run(run.id)
    error = current.error || "Failed to spawn runner: #{inspect(reason)}"
    {:ok, failed} = Pipeline.update_run(current, %{error: error, pending_answer: run.pending_answer})

    {:error, {:spawn_failed, reason, failed}}
  end

  defp take_answer(%Run{id: id}) do
    {_taken, _rows} = Repo.update_all(from(r in Run, where: r.id == ^id), set: [pending_answer: nil])
    :ok
  end

  defp insert_os_process(%Run{task: %Task{} = task} = run, stream_path, token_hash) do
    platform =
      if match?(%Run{role: %Role{stage: stage}} when stage in [:qa, :demo], run),
        do: run.platform || :web,
        else: Task.sandbox_platform(task)

    attrs = %{
      platform: platform,
      run_id: run.id,
      task_id: run.task_id,
      stream_path: stream_path,
      status: :starting,
      started_at: DateTime.utc_now(),
      mcp_token_hash: token_hash
    }

    %OsProcess{}
    |> OsProcess.changeset(attrs)
    |> Repo.insert!()
  end
end
