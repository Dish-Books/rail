defmodule Rail.Pipeline.Actions.RunFinished do
  @moduledoc """
  The one thing that happens when an OS process exits.

  The run layer calls this from the process's own row, so it works the same
  whether the Follower saw the exit or `Rail.Tools.Boot` found the process already
  gone after a restart. Nothing is wired in at spawn time: the task, the run and
  the role are all on the row.

  There is no such thing as a chat turn here. A stage's own dispatch and a message
  the human typed are the same event — a process carrying this run exited — and
  they settle identically. What separates them is not how they started but what
  the agent did: the run is recorded, what it asked through `ask_questions` becomes
  its round, and a run that came back clean with nothing outstanding has its stage's finish applied. A
  run that stopped half way says nothing, so nothing happens to it, and the next
  message picks it up where it left off.

  A run that already had its say is latched at `stage_outcome: :done` and is left
  alone however many times it is messaged afterwards. `enter_stage/3` is what
  unlatches it, which is why nothing here moves a task: a stage's own finish
  does, when what it concluded leaves nobody anything to decide. The Review lead
  is the exception: each message reopens its latch, and each turn that ends with
  its review saved earns it again.
  """

  import Ecto.Query
  import Rail.Pipeline.Utils.BroadcastPipelineChanged
  import Rail.Pipeline.Utils.CheckRunFinished
  import Rail.Pipeline.Utils.CiRunFinished
  import Rail.Pipeline.Utils.CustomStageRunFinished
  import Rail.Pipeline.Utils.DispatchMessage
  import Rail.Pipeline.Utils.EngineerRunFinished
  import Rail.Pipeline.Utils.PlanRunFinished
  import Rail.Pipeline.Utils.QuestionQueue
  import Rail.Pipeline.Utils.RefreshTaskPlatforms
  import Rail.Pipeline.Utils.RegisterAskedQuestions
  import Rail.Pipeline.Utils.ReviewRunFinished
  import Rail.Pipeline.Utils.SetupRunFinished
  import Rail.Pipeline.Utils.UnsentRound
  import Rail.Pipeline.Utils.WithTaskLock

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Workers.NotifyOwner
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Scope
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @continue "Your last turn stopped because the account it ran on hit its usage limit. This turn runs on another " <>
              "account in a new sandbox, so open again any browser or device session you were using, then continue " <>
              "from where you stopped."

  @lost "Your last turn stopped because its sandbox was lost. This turn runs in a new sandbox on the same " <>
          "checkout, so anything that was running in the old one, such as a server, a build, or a browser or device " <>
          "session, is gone. Start again what you need, then continue from where you stopped."

  @doc """
  Settles the run whose OS process just exited, against `outcome`. A turn that ended on its account's usage limit is
  not settled: the account is marked used up and the run's conversation goes on in a turn of its own, which lands
  on an account with usage left or waits for the earliest reset. A turn that lost its sandbox goes on the same way in
  a new one, once in a row; lost again straight after, it settles with why, for a person to pick up. A CI run that
  a newer one on its platform replaced settles nothing, since the newer run decides.
  """
  def run_finished(%OsProcess{} = os_process, outcome \\ %{}, opts \\ []) do
    case {exit_code(outcome, nil), Repo.get(Run, os_process.run_id)} do
      {-1, _run} -> finish_run(os_process, outcome, opts)
      {_code, %Run{task_id: task_id}} -> with_task_lock(task_id, fn -> finish_run(os_process, outcome, opts) end)
      {_code, nil} -> {:error, :invalid_state}
    end
  end

  defp finish_run(%OsProcess{} = os_process, outcome, opts) do
    case Repo.preload(os_process, [run: [:task, :role]], force: true) do
      %OsProcess{run: %Run{task: %Task{}} = run} = os_process ->
        cond do
          OsProcess.beside_agent?(os_process) -> {:ok, finish_beside(run, os_process, outcome)}
          superseded_ci?(os_process) -> {:ok, finish_superseded(run, os_process)}
          true -> {:ok, finish_settled(os_process, outcome, opts)}
        end

      _unresolved ->
        {:error, :invalid_state}
    end
  end

  defp finish_beside(%Run{} = run, %OsProcess{kind: :check} = os_process, _outcome) do
    os_process |> OsProcess.changeset(%{status: :finished}) |> Repo.update!()
    run
  end

  defp finish_beside(%Run{} = run, %OsProcess{} = os_process, outcome) do
    os_process |> OsProcess.changeset(%{status: :finished}) |> Repo.update!()

    run
    |> setup_beside_finished(exit_code(outcome, %Run{}), error(outcome, %Run{}))
    |> broadcast_pipeline_changed()
  end

  defp superseded_ci?(%OsProcess{kind: :ci} = os_process) do
    Repo.exists?(
      from p in OsProcess,
        where:
          p.task_id == ^os_process.task_id and p.kind == :ci and p.platform == ^os_process.platform and
            p.inserted_at > ^os_process.inserted_at
    )
  end

  defp superseded_ci?(%OsProcess{}), do: false

  defp finish_superseded(%Run{} = run, %OsProcess{} = os_process) do
    os_process |> OsProcess.changeset(%{status: :finished}) |> Repo.update!()

    Pipeline.append_run_events(run.id, nil, [
      "[rail] An earlier CI run ended after a newer one started, so its result is left to the newer run."
    ])

    run
  end

  defp finish_settled(%OsProcess{run: %Run{} = run} = os_process, %{usage_limit: %{} = limit}, opts)
       when is_binary(run.conversation_id) and run.conversation_id != "" do
    _marked = Tools.mark_backend_used_up(os_process.backend_id, limit)
    go_on(os_process, limit_line(limit), @continue, opts)
  end

  defp finish_settled(
         %OsProcess{kind: :agent, ended_reason: :sandbox_lost, run: %Run{} = run} = os_process,
         outcome,
         opts
       )
       when is_binary(run.conversation_id) and run.conversation_id != "" do
    why = error(outcome, run)

    if lost_just_before?(os_process) do
      error =
        "This turn lost its sandbox twice in a row, so it was not resumed again. #{why} Message it to go on when ready."

      finish_turn(os_process, Map.put(outcome, :error, error), opts)
    else
      line = "This turn lost its sandbox before it finished, so it goes on from where it stopped in a new one. #{why}"
      go_on(os_process, line, @lost, opts)
    end
  end

  defp finish_settled(%OsProcess{} = os_process, outcome, opts), do: finish_turn(os_process, outcome, opts)

  defp go_on(%OsProcess{run: %Run{} = run} = os_process, line, continue, opts) do
    os_process |> OsProcess.changeset(%{status: :finished}) |> Repo.update!()
    run = end_interrupted_turn(run)

    Pipeline.append_run_events(run.id, os_process.id, ["[rail] #{line}"])

    queued = if run.pending_chat in [nil, ""], do: continue, else: continue <> "\n\n" <> run.pending_chat
    {:ok, run} = run |> Run.changeset(%{pending_chat: queued}) |> Repo.update()

    run = %{run | task: os_process.run.task, role: os_process.run.role}
    _dispatched = dispatch_message(run, opts)
    broadcast_pipeline_changed(run)
  end

  defp lost_just_before?(%OsProcess{id: id, run_id: run_id}) do
    from(p in OsProcess,
      where: p.run_id == ^run_id and p.kind == :agent and p.id != ^id,
      order_by: [desc: p.inserted_at, desc: p.id],
      limit: 1,
      select: p.ended_reason
    )
    |> Repo.one()
    |> Kernel.==(:sandbox_lost)
  end

  defp finish_turn(%OsProcess{} = os_process, outcome, opts) do
    os_process
    |> settle_run(outcome)
    |> end_turn(os_process)
    |> finish(os_process, opts)
    |> notify_owner(os_process)
    |> drain_queued_message(os_process, opts)
    |> send_rail_answers(os_process)
    |> broadcast_pipeline_changed()
  end

  defp end_interrupted_turn(%Run{role: %Role{stage: stage}, task: %Task{} = task} = run)
       when stage in [:plan, :qa, :demo, :engineer] do
    :ok = Tools.stop_browser_session(task, to_string(stage))
    run
  end

  defp end_interrupted_turn(%Run{} = run), do: run

  defp limit_line(%{type: type}) do
    window =
      case type do
        "five_hour" -> "5-hour limit"
        "seven_day" -> "weekly limit"
        _other -> "usage limit"
      end

    "The account this turn ran on hit its #{window}, so the turn goes on from where it stopped on an account with " <>
      "usage left, or waits for the earliest reset when every account is used up."
  end

  defp settle_run(%OsProcess{run: %Run{} = run} = os_process, outcome) do
    os_process |> OsProcess.changeset(%{status: :finished}) |> Repo.update!()

    status = settled_status(run)

    completed_at =
      if status == :blocked_on_input, do: run.completed_at || DateTime.utc_now(), else: DateTime.utc_now()

    attrs = %{
      status: status,
      completed_at: completed_at,
      exit_code: exit_code(outcome, run),
      error: error(outcome, run)
    }

    attrs =
      case usage(outcome) do
        %Run.Usage{} = usage -> Map.put(attrs, :usage, usage)
        nil -> attrs
      end

    {:ok, settled} = run |> Run.changeset(attrs) |> Repo.update()
    %{settled | task: run.task, role: run.role}
  end

  defp settled_status(%Run{status: :blocked_on_input}), do: :blocked_on_input
  defp settled_status(%Run{}), do: :finished

  defp exit_code(%{exit_code: code}, _run) when is_integer(code), do: code
  defp exit_code(%{"exit_code" => code}, _run) when is_integer(code), do: code
  defp exit_code(_outcome, %Run{exit_code: code}) when is_integer(code), do: code
  defp exit_code(_outcome, _run), do: 0

  defp error(%{error: error}, _run) when is_binary(error), do: error
  defp error(%{"error" => error}, _run) when is_binary(error), do: error
  defp error(_outcome, %Run{error: error}) when is_binary(error), do: error
  defp error(_outcome, _run), do: nil

  defp usage(%{usage: %Run.Usage{} = usage}), do: usage
  defp usage(%{usage: usage}) when is_map(usage), do: struct(Run.Usage, usage)
  defp usage(%{"usage" => %Run.Usage{} = usage}), do: usage
  defp usage(%{"usage" => usage}) when is_map(usage), do: struct(Run.Usage, usage)
  defp usage(_other), do: nil

  defp end_turn(%Run{role: %Role{stage: stage}, task: %Task{} = task} = run, %OsProcess{kind: :agent})
       when stage in [:plan, :qa, :demo] do
    :ok = Tools.stop_browser_session(task, to_string(stage))
    run
  end

  defp end_turn(%Run{role: %Role{stage: :engineer}, task: %Task{} = task} = run, %OsProcess{kind: :agent}) do
    :ok = Tools.stop_browser_session(task, "engineer")
    say_uncommitted(%{run | task: refresh_task_platforms(task)})
  end

  defp end_turn(%Run{} = run, %OsProcess{}), do: run

  defp say_uncommitted(%Run{task: %Task{} = task} = run) do
    if Task.checkout_present?(task) and Git.checkout_dirty?(task) do
      Pipeline.append_run_events(run.id, nil, [
        "[rail] This turn left uncommitted changes in the checkout. Rail sends on only what is committed, so they wait for the next turn to commit them."
      ])
    end

    run
  end

  defp finish(%Run{} = run, %OsProcess{kind: :setup}, opts), do: setup_run_finished(run, opts)
  defp finish(%Run{} = run, %OsProcess{kind: :ci} = os_process, _opts), do: ci_run_finished(run, os_process)

  defp finish(%Run{} = run, %OsProcess{}, opts) do
    case register_asked_questions(run) do
      [] -> maybe_finish(run, opts)
      _asked -> run
    end
  end

  defp maybe_finish(%Run{} = run, opts) do
    if concluded?(run) do
      case apply_finish(run, opts) do
        {:open, open} -> open
        finished -> latch_done(finished)
      end
    else
      run
    end
  end

  defp apply_finish(%Run{} = run, opts) do
    finish_action(run).(run, opts)
  rescue
    exception -> fail(run, Exception.message(exception))
  end

  defp fail(%Run{} = run, error) do
    {:ok, failed} = run |> Run.changeset(%{error: error}) |> Repo.update()
    %{failed | task: run.task, role: run.role}
  end

  defp concluded?(%Run{role: %Role{stage: :review_lead}} = run) do
    run.exit_code == 0 and not asked_anything_open?(run)
  end

  defp concluded?(%Run{} = run) do
    run.stage_outcome == :in_progress and
      run.exit_code == 0 and
      not asked_anything_open?(run)
  end

  defp asked_anything_open?(%Run{id: run_id, task_id: task_id}) do
    Enum.any?(pending_questions(task_id), &(&1.run_id == run_id))
  end

  defp finish_action(%Run{role: %Role{stage: :plan}}), do: &plan_run_finished/2
  defp finish_action(%Run{role: %Role{stage: :engineer}}), do: &engineer_run_finished/2
  defp finish_action(%Run{role: %Role{stage: :review_lead}}), do: &review_run_finished/2

  defp finish_action(%Run{role: %Role{stage: stage}}) when stage in [:qa, :review], do: &check_run_finished/2
  defp finish_action(%Run{role: %Role{custom_stage: name}}) when is_binary(name), do: &custom_stage_run_finished/2

  defp finish_action(%Run{}), do: fn run, _opts -> run end

  defp latch_done(%Run{error: error} = run) when is_binary(error), do: run

  defp latch_done(%Run{status: status} = run) when status in [:running, :waiting_for_resources, :waiting_for_usage],
    do: run

  defp latch_done(%Run{} = run) do
    {:ok, latched} = run |> Run.changeset(%{stage_outcome: :done}) |> Repo.update()
    %{latched | task: run.task, role: run.role}
  end

  defp notify_owner(%Run{} = run, %OsProcess{ended_reason: :stopped}), do: run

  defp notify_owner(%Run{} = run, %OsProcess{id: os_process_id, run: %Run{} = before} = os_process) do
    settled = Repo.get!(Run, run.id)

    started_waiting? =
      (settled.status == :blocked_on_input and before.status != :blocked_on_input) or
        (settled.stage_outcome == :done and before.stage_outcome != :done) or
        (is_binary(settled.error) and is_nil(before.error) and settled.stage_outcome != :done)

    if started_waiting? and not drains?(settled, os_process) and not rail_answers_whole_round?(settled, os_process),
      do: {:ok, _job} = %{run_id: run.id, os_process_id: os_process_id} |> NotifyOwner.new() |> Oban.insert()

    run
  end

  defp drain_queued_message(%Run{} = run, %OsProcess{} = os_process, opts) do
    if drains?(run, os_process), do: dispatch_message(run, opts)
    run
  end

  defp drains?(%Run{pending_chat: nil}, %OsProcess{}), do: false

  defp drains?(%Run{error: error}, %OsProcess{kind: :setup}) when is_binary(error), do: false

  defp drains?(%Run{status: status}, %OsProcess{}) when status in [:running, :waiting_for_resources, :waiting_for_usage],
    do: false

  defp drains?(%Run{task_id: task_id}, %OsProcess{}), do: pending_questions(task_id) == []

  defp send_rail_answers(%Run{} = run, %OsProcess{} = os_process) do
    if rail_answers_whole_round?(run, os_process) do
      _sent = Pipeline.send_answers(Scope.for_system(), run)
      %{Repo.get!(Run, run.id) | task: run.task, role: run.role}
    else
      run
    end
  end

  defp rail_answers_whole_round?(%Run{}, %OsProcess{ended_reason: reason}) when reason in [:stopped, :handed_over],
    do: false

  defp rail_answers_whole_round?(%Run{} = run, %OsProcess{}) do
    round = unsent_round(run)
    round != [] and Enum.all?(round, &(&1.status == :answered and &1.answered_by_rail))
  end
end
