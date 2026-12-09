defmodule RailWeb.Components.UpNext do
  @moduledoc """
  The runs waiting on a human, longest-waiting first.

  The first leads as a card and the rest follow as rows. What the human does next,
  reading a ticket or answering a question, needs the task in front of them, so
  every entry is a way there. The one exception is a task whose review finished and
  that nobody has marked ready: marking it is one decision with nothing to read, so
  its row carries a Finalize button that marks it, shown only when marking would take
  it. While another agent works on the task the row names that agent where the button
  was, and with no pull request it says so. A fix plan not yet approved takes the
  button away too: a plan waiting on approval is what the row opens, and one still
  being written leaves the row a way to the task.
  """
  use RailWeb, :html

  import RailWeb.Utils.StageLabel

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task

  attr :runs, :list, required: true, doc: "waiting runs, each with its task's runs and their roles loaded"
  attr :blocked, :list, default: []
  attr :refusal, :map, default: nil

  def up_next(assigns) do
    picking =
      for %Run{task: %Task{stage: :plan} = task} = run <- assigns.runs,
          Run.state(run) == :done and waiting_on_pick?(task),
          into: MapSet.new(),
          do: run.id

    fix_plans = for run <- assigns.runs, waiting_fix_plan?(run), into: MapSet.new(), do: run.id

    approving =
      for %Run{task: %Task{stage: :custom} = task} = run <- assigns.runs,
          custom_stage_waiting?(task, run),
          into: MapSet.new(),
          do: run.id

    checks =
      for run <- assigns.runs,
          finalizing?(run) and not MapSet.member?(fix_plans, run.id),
          into: %{},
          do: {run.id, Pipeline.check_mark_ready(run.task)}

    markable = for {id, :ok} <- checks, into: MapSet.new(), do: id

    held =
      for {id, {:error, reason}} <- checks, reason in [:stage_running, :no_pull_request], into: %{}, do: {id, reason}

    featured = Enum.find(assigns.runs, &(not finalizing?(&1) or MapSet.member?(fix_plans, &1.id)))

    assigns =
      assigns
      |> assign(:featured, featured)
      |> assign(:rest, List.delete(assigns.runs, featured))
      |> assign(:picking, picking)
      |> assign(:fix_plans, fix_plans)
      |> assign(:approving, approving)
      |> assign(:markable, markable)
      |> assign(:held, held)
      |> assign(:featured_icon, featured_icon(featured, fix_plans))
      |> assign(:refusal_line, assigns.refusal && refusal_line(assigns.refusal))
      |> assign(:show_connect_github, match?(%{reason: :github_not_linked}, assigns.refusal))

    ~H"""
    <div id="up-next" data-qa="up-next" class="space-y-3">
      <p
        :if={@refusal_line}
        id="up-next-error"
        role="alert"
        class="flex items-center gap-1.5 text-xs text-red-600 dark:text-red-400"
      >
        <.icon name="pi-warning-circle" class="size-3.5" />
        <span>
          {@refusal_line}
          <.link
            :if={@show_connect_github}
            navigate={~p"/settings/connected-accounts"}
            class="font-semibold underline underline-offset-2 hover:text-red-500 dark:hover:text-red-300"
          >
            Connected accounts
          </.link>
        </span>
      </p>

      <p
        :if={@runs == [] and @blocked == []}
        id="up-next-empty"
        class="rounded-xl border border-dashed border-slate-300 dark:border-slate-700 px-5 py-6 text-sm text-center text-slate-500 dark:text-slate-400"
      >
        Nothing is waiting on you.
      </p>

      <.link
        :if={@featured}
        navigate={waiting_path(@featured, MapSet.member?(@fix_plans, @featured.id))}
        id={"up-next-featured-#{@featured.id}"}
        data-qa="up-next-featured"
        class="@container group block rounded-xl border border-amber-300 dark:border-amber-800/70 bg-amber-50 dark:bg-amber-950/30 px-5 py-4 transition-colors hover:bg-amber-100/70 dark:hover:bg-amber-950/50"
      >
        <div class="flex flex-col gap-4 @lg:flex-row @lg:items-center">
          <div class="min-w-0 flex-1">
            <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
              <span
                data-qa="up-next-chip"
                class={[
                  "inline-flex items-center whitespace-nowrap px-2 py-0.5 rounded text-[11px] font-bold uppercase tracking-wider",
                  tone(@featured, @approving).chip
                ]}
              >
                <.icon :if={@featured_icon} name={@featured_icon} class="size-3 -ml-0.5 mr-1" />{chip(
                  @featured,
                  @approving
                )}
              </span>
              <span class="font-mono text-xs text-slate-600 dark:text-slate-400 truncate">
                {@featured.task.issue.identifier} · {Task.stage_label(@featured.task)}
                <span :if={parent_identifier(@featured)} class="text-slate-500 dark:text-slate-400">
                  in {parent_identifier(@featured)}
                </span>
              </span>
            </div>

            <h3 class="mt-2 text-lg font-semibold leading-snug text-slate-900 dark:text-slate-100">
              {@featured.task.issue.title}
            </h3>

            <p data-qa="up-next-summary" class="mt-1 text-sm text-slate-600 dark:text-slate-400">
              {summary(@featured, @picking, @fix_plans, @approving)}
            </p>
          </div>

          <span
            data-qa="up-next-action"
            class={[
              "self-start @lg:self-center shrink-0 inline-flex items-center px-4 py-2 rounded-lg text-sm font-semibold transition-colors",
              tone(@featured, @approving).action
            ]}
          >
            <.icon :if={@featured_icon} name={@featured_icon} class="size-[15px] mr-1.5" />{verb(
              @featured,
              @picking,
              @fix_plans,
              @approving
            )}
          </span>
        </div>
      </.link>

      <.row
        :for={run <- @rest}
        run={run}
        path={waiting_path(run, MapSet.member?(@fix_plans, run.id))}
        detail={detail(run, @picking, @fix_plans, @approving)}
        verb={verb(run, @picking, @fix_plans, @approving)}
        finalize={MapSet.member?(@markable, run.id)}
        working={@held[run.id] == :stage_running && Task.running_run(run.task)}
        no_pull_request={@held[run.id] == :no_pull_request}
      />

      <.link
        :for={%{status: status, parent: parent} <- @blocked}
        navigate={~p"/tasks/#{parent.id}?child=#{status.identifier}"}
        id={"up-next-blocked-#{status.task.id}"}
        data-qa="up-next-row"
        class="group flex items-center gap-4 rounded-xl border border-slate-200 dark:border-slate-700/70 bg-white dark:bg-slate-800/40 px-5 py-3.5 transition-colors hover:bg-slate-50 dark:hover:bg-slate-800/70"
      >
        <span class="font-mono text-xs text-slate-500 dark:text-slate-400 shrink-0 w-16">
          {status.identifier}
        </span>
        <span class="min-w-0 flex-1 truncate text-sm text-slate-900 dark:text-slate-100">
          {status.task.issue.title} ·
          <span class="text-amber-700 dark:text-amber-300">{status.line}</span>
        </span>
        <span class="shrink-0 font-mono text-xs text-slate-500 dark:text-slate-400">
          in {parent.issue.identifier}
        </span>
        <span class="shrink-0 text-sm font-semibold text-blue-600 dark:text-blue-400 group-hover:underline">
          Open
        </span>
      </.link>
    </div>
    """
  end

  defp row(%{finalize: true} = assigns) do
    ~H"""
    <div
      id={"up-next-finalize-row-#{@run.id}"}
      data-qa="up-next-row"
      class="group relative flex items-center gap-4 rounded-xl border border-slate-200 dark:border-slate-700/70 bg-white dark:bg-slate-800/40 pl-5 pr-3 py-2.5 transition-colors hover:bg-slate-50 dark:hover:bg-slate-800/70"
    >
      <.link
        navigate={@path}
        title={"Open #{@run.task.issue.identifier} without marking it"}
        class="flex min-w-0 flex-1 items-center gap-4 rounded after:absolute after:inset-0 after:rounded-xl focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-blue-500"
      >
        <.row_text run={@run} detail={@detail} />
      </.link>
      <.button
        id={"up-next-finalize-#{@run.id}"}
        variant="primary"
        size="sm"
        class="relative z-10"
        phx-click="mark_ready"
        phx-value-task_id={@run.task_id}
        title="Mark ready for a tech lead"
      >
        <.icon name="pi-flag" class="size-3.5" />Finalize
      </.button>
    </div>
    """
  end

  defp row(%{working: %Run{}} = assigns) do
    ~H"""
    <.link
      navigate={@path}
      id={"up-next-row-#{@run.id}"}
      data-qa="up-next-row"
      class="group flex items-center gap-4 rounded-xl border border-slate-200 dark:border-slate-700/70 bg-white dark:bg-slate-800/40 px-5 py-3.5 transition-colors hover:bg-slate-50 dark:hover:bg-slate-800/70 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500"
    >
      <.row_text run={@run} detail={@detail} />
      <.working_run id={"up-next-working-#{@run.id}"} run={@working} class="text-xs" />
    </.link>
    """
  end

  defp row(%{no_pull_request: true} = assigns) do
    ~H"""
    <.link
      navigate={@path}
      id={"up-next-row-#{@run.id}"}
      data-qa="up-next-row"
      class="group flex items-center gap-4 rounded-xl border border-slate-200 dark:border-slate-700/70 bg-white dark:bg-slate-800/40 px-5 py-3.5 transition-colors hover:bg-slate-50 dark:hover:bg-slate-800/70 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500"
    >
      <.row_text run={@run} detail={@detail} />
      <span
        id={"up-next-no-pr-#{@run.id}"}
        class="shrink-0 inline-flex items-center gap-1.5 whitespace-nowrap text-xs font-semibold text-slate-500 dark:text-slate-400"
      >
        <.icon name="pi-git-pull-request" class="size-4" />No pull request yet
      </span>
    </.link>
    """
  end

  defp row(assigns) do
    ~H"""
    <.link
      navigate={@path}
      id={"up-next-row-#{@run.id}"}
      data-qa="up-next-row"
      class="group flex items-center gap-4 rounded-xl border border-slate-200 dark:border-slate-700/70 bg-white dark:bg-slate-800/40 px-5 py-3.5 transition-colors hover:bg-slate-50 dark:hover:bg-slate-800/70 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500"
    >
      <.row_text run={@run} detail={@detail} />
      <span class="shrink-0 text-sm font-semibold text-blue-600 dark:text-blue-400 group-hover:underline">
        {@verb}
      </span>
    </.link>
    """
  end

  defp row_text(assigns) do
    ~H"""
    <span class="font-mono text-xs text-slate-500 dark:text-slate-400 shrink-0 w-16">
      {@run.task.issue.identifier}
    </span>
    <span class="min-w-0 flex-1 truncate text-sm text-slate-900 dark:text-slate-100">
      {@run.task.issue.title} · <span class="text-slate-500 dark:text-slate-400">{@detail}</span>
    </span>
    <span
      :if={parent_identifier(@run)}
      data-qa="up-next-parent"
      class="shrink-0 font-mono text-xs text-slate-500 dark:text-slate-400"
    >
      in {parent_identifier(@run)}
    </span>
    """
  end

  defp refusal_line(%{reason: :github_not_linked}), do: "Connect GitHub to mark a task ready."
  defp refusal_line(%{identifier: identifier, reason: reason}), do: "#{identifier} is not marked ready. #{why(reason)}"

  defp why(:stage_running), do: "An agent is working on it again."
  defp why(:fix_plan_waiting), do: "Its fix plan waits on approval."
  defp why(:no_pull_request), do: "It has no pull request yet."
  defp why(:not_found), do: "It is not in a project you can open."
  defp why({:invalid_stage, stage}), do: "It is at #{Task.stage_label(stage)}."

  defp parent_identifier(%Run{task: %Task{parent_task: %Task{issue: %{identifier: identifier}}}}), do: identifier
  defp parent_identifier(%Run{}), do: nil

  defp featured_icon(%Run{task: %Task{} = task} = run, fix_plans) do
    cond do
      review_waiting?(task, run) -> run_state_style(run, task).icon
      MapSet.member?(fix_plans, run.id) -> "pi-list-checks"
      true -> nil
    end
  end

  defp featured_icon(nil, _fix_plans), do: nil

  defp chip(run, approving) do
    case state(run, approving) do
      :done -> if ready_to_merge?(run), do: "Ready to merge", else: "Ready for review"
      :blocked -> "Needs an answer"
      _stalled -> "Needs a fix"
    end
  end

  defp verb(run, picking, fix_plans, approving) do
    case state(run, approving) do
      :done ->
        cond do
          MapSet.member?(fix_plans, run.id) -> "Review"
          finalizing?(run) -> "Finalize"
          ready_to_merge?(run) -> "Ready to merge"
          MapSet.member?(picking, run.id) -> "Pick"
          true -> "Review"
        end

      :blocked ->
        "Answer"

      _stalled ->
        "Fix"
    end
  end

  defp summary(run, picking, fix_plans, approving) do
    case state(run, approving) do
      :done ->
        cond do
          MapSet.member?(fix_plans, run.id) -> "Waiting on you to approve the fix plan."
          MapSet.member?(approving, run.id) -> "Waiting on you to approve the #{run.task.custom_stage} file."
          ready_to_merge?(run) -> "The review is finished, and the pull request is waiting on you to merge it."
          MapSet.member?(picking, run.id) -> "Waiting on you to pick a design."
          true -> "Waiting on you to read the #{work(run)}."
        end

      :blocked ->
        asked(run)

      _stalled ->
        stalled(run)
    end
  end

  defp detail(run, picking, fix_plans, approving) do
    case state(run, approving) do
      :done ->
        cond do
          MapSet.member?(fix_plans, run.id) -> "fix plan to approve"
          MapSet.member?(approving, run.id) -> "#{run.task.custom_stage} file to approve"
          finalizing?(run) or ready_to_merge?(run) -> "review finished"
          MapSet.member?(picking, run.id) -> "pick a design"
          true -> "#{work(run)} ready for review"
        end

      :blocked ->
        "#{run.role.name} asked #{questions(run)}"

      _stalled ->
        stalled(run)
    end
  end

  defp asked(run) do
    unsent = Enum.filter(run.questions, &(&1.delivered_at == nil))

    case Enum.find(run.questions, &(&1.status == :pending)) do
      %Question{prompt: prompt} ->
        prompt

      nil ->
        if unsent != [] and Enum.all?(unsent, &(&1.status == :dismissed)),
          do: "Every question is dismissed. Close the round from the task.",
          else: "Every question is answered and ready to send."
    end
  end

  defp stalled(%Run{error: error}) when is_binary(error), do: error

  defp stalled(%Run{} = run) do
    if Run.resumable?(run),
      do: "#{run.role.name} stopped before finishing. Send it a message to pick up where it left off.",
      else: "#{run.role.name} stopped before finishing. Retry it to start again from its brief."
  end

  defp tone(run, approving) do
    if state(run, approving) in [:failed, :stopped] do
      %{chip: "bg-red-500 text-white", action: "bg-red-500 text-slate-950 group-hover:bg-red-400"}
    else
      %{chip: "bg-amber-500 text-slate-950", action: "bg-amber-500 text-slate-950 group-hover:bg-amber-400"}
    end
  end

  defp state(run, approving), do: if(MapSet.member?(approving, run.id), do: :done, else: Run.state(run))

  defp work(%Run{task: %Task{stage: :plan}}), do: "plan"
  defp work(%Run{task: %Task{stage: :engineer}}), do: "diff"
  defp work(%Run{task: %Task{stage: :review}}), do: "findings"

  defp questions(%Run{questions: [_one]}), do: "a question"
  defp questions(%Run{questions: questions}), do: "#{length(questions)} questions"
end
