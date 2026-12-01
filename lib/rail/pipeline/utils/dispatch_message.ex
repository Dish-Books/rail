defmodule Rail.Pipeline.Utils.DispatchMessage do
  @moduledoc """
  Sends whatever is queued on a run to the agent holding that conversation.

  The queued text is taken off the run as it goes out, so `pending_chat` means
  one thing only: a message the human has written that the agent has not seen.
  That is what lets someone type while the agent is still working — the message
  waits on the row rather than being appended to the turn already in flight — and
  what lets `stop_run/3` hand an undelivered message back to the composer.

  A dispatch that never reaches a process puts the text back, so a failed send
  degrades to a message that is still queued rather than one that is lost.
  """

  import Rail.Pipeline.Utils.BroadcastPipelineChanged
  import Rail.Pipeline.Utils.DeliverPlanComments
  import Rail.Pipeline.Utils.PrepareCheckout
  import Rail.Pipeline.Utils.PrepareTurn
  import Rail.Pipeline.Utils.StartSetup
  import Rail.Pipeline.Utils.UpdatePlanBranch
  import Rail.Pipeline.Utils.WithTaskLock

  alias Ecto.Adapters.SQL.Sandbox
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Dispatches `run`'s queued message.

  Spawns in the background, under the task's lock, by default. `async: false` runs it inline in the caller's process,
  taking no lock, and returns `{:ok, os_process}`, which is what a caller that needs to see the spawn itself passes.
  """
  def dispatch_message(%Run{} = run, opts \\ []) do
    :ok = deliver_plan_comments(run)

    if Keyword.get(opts, :async, true) do
      caller = self()

      Elixir.Task.Supervisor.start_child(Rail.TaskSupervisor, fn ->
        allow_sandbox(caller)
        with_task_lock(run.task_id, fn -> execute(run, opts) end)
      end)

      {:ok, run}
    else
      execute(run, opts)
    end
  end

  defp execute(%Run{} = run, opts) do
    with %Run{task: %Task{}, role: %Role{}} = run <- run |> reload() |> reopen(),
         true <- open?(run),
         {:ok, role} <- Roles.get_role(id: run.role_id),
         %Project{} = project <- Repo.get(Project, run.task.project_id),
         {:ok, task, checkout_path} <- checkout(project, run.task) do
      case start_setup(%{run | task: task}) do
        :not_needed ->
          send_message(task, role, run, checkout_path, opts)

        {:ok, %OsProcess{} = os_process} ->
          broadcast_changed(os_process.run)
          {:ok, os_process}

        {:error, %Run{} = failed} ->
          broadcast_changed(failed)
          {:error, :setup_failed}
      end
    else
      nil -> {:error, :invalid_state}
      false -> {:error, :invalid_state}
      {:error, reason} -> fail(run, reason)
    end
  end

  defp open?(%Run{role: %Role{stage: :curator}, task: %Task{merged_at: %DateTime{}}}), do: false
  defp open?(%Run{}), do: true

  defp reload(%Run{id: id}), do: Run |> Repo.get(id) |> Repo.preload([:task, :role])

  defp reopen(%Run{role: %Role{stage: :review_lead}, stage_outcome: :done, pending_chat: queued} = run)
       when queued not in [nil, ""] do
    {:ok, reopened} = run |> Run.changeset(%{stage_outcome: :in_progress}) |> Repo.update()
    broadcast_changed(reopened)
    %{reopened | task: run.task, role: run.role}
  end

  defp reopen(run), do: run

  defp checkout(%Project{} = project, %Task{} = task) do
    case prepare_checkout(project, task) do
      {:ok, task, resolved} -> {:ok, task, resolved}
      {:error, reason} -> {:error, {:checkout_failed, reason}}
    end
  end

  defp send_message(%Task{}, %Role{}, %Run{pending_chat: queued}, _checkout_path, _opts) when queued in [nil, ""] do
    {:error, :nothing_queued}
  end

  defp send_message(%Task{} = task, %Role{} = role, %Run{} = run, checkout_path, _opts) do
    message = run.pending_chat

    {:ok, run} =
      run
      |> Run.changeset(%{
        pending_chat: nil,
        ci_failure_streak: 0,
        status: :running,
        error: nil,
        exit_code: nil,
        started_at: run.started_at || DateTime.utc_now()
      })
      |> Repo.update()

    broadcast_changed(run)

    {:ok, task} = task |> Task.changeset(%{checkout_path: checkout_path}) |> Repo.update()
    behind = if role.stage == :engineer, do: prepare_turn(%{run | task: task}), else: ""
    if role.stage == :plan, do: :ok = update_plan_branch(%{run | task: task})
    pick = if role.stage == :plan, do: unheard_pick(run, task, message), else: ""

    argv =
      Tools.build_args(
        prompt: behind <> pick <> message,
        model: role.model,
        reasoning_effort: role.reasoning_effort || "high",
        read_only: false,
        system_prompt: system_prompt(task, role),
        conversation_id: run.conversation_id,
        work_dir: checkout_path
      )

    case Tools.start_os_process(run, argv) do
      {:ok, %OsProcess{} = os_process} ->
        if role.stage == :plan, do: start_setup_beside(%{run | task: task})
        {:ok, os_process}

      {:error, {:spawn_failed, reason, _run}} ->
        requeue(run, message)
        fail(run, {:spawn_failed, reason})

      {:error, :dispatch_disabled} ->
        requeue(run, message)
        {:error, :dispatch_disabled}
    end
  end

  defp system_prompt(%Task{} = task, %Role{custom_stage: name}) when is_binary(name),
    do: Issue.custom_stage(Repo.preload(task, :issue).issue, name).prompt

  defp system_prompt(%Task{}, %Role{} = role), do: role.system_prompt

  defp unheard_pick(%Run{} = run, %Task{} = task, message) do
    with %{picked: key, options: options} when is_binary(key) <- Pipeline.read_design(task, pages: false),
         %{title: title} <- Enum.find(options, &(&1.key == key)),
         false <- match?(%Round{design: %{key: ^key}}, Pipeline.read_plan(task)),
         false <- String.contains?(message, "(#{key}).") do
      Pipeline.append_run_events(run.id, nil, ["[rail] Sent with the pick: #{title} (#{key})."])
      "I picked #{title} (#{key}).\n\n"
    else
      _no_pick_or_heard -> ""
    end
  end

  defp requeue(%Run{} = run, message) do
    run |> Run.changeset(%{pending_chat: message}) |> Repo.update!() |> broadcast_changed()
  end

  defp broadcast_changed(%Run{id: id} = run) do
    Phoenix.PubSub.broadcast(Rail.PubSub, "run:#{id}", {:run_changed, id})
    broadcast_pipeline_changed(run)
  end

  defp fail(%Run{} = run, reason) do
    Pipeline.append_run_events(run.id, nil, ["[rail] That message was not delivered: #{inspect(reason)}"])
    {:error, reason}
  end

  # coveralls-ignore-start (test sandbox fallback)
  defp allow_sandbox(caller_pid) do
    if Code.ensure_loaded?(Sandbox) and is_pid(caller_pid) do
      Sandbox.allow(Repo, caller_pid, self())
    end
  rescue
    _error -> :ok
  end

  # coveralls-ignore-stop
end
