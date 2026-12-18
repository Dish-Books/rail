defmodule RailWeb.TaskLive do
  @moduledoc """
  One task on one page: a header with every decision a person makes on it, a rail of the task's items, and the
  item picked beside it. The items are the issue, the plan with the conversation beside it, every comment on the
  task and, once there is something of each to read, the findings, the next round's plan, the diff, the screens, the
  demo and the browser; a split adds its children. The item, the agent the conversation reads and a split's child
  are in the URL, so a refresh comes back to them.

  The conversation takes messages for Plan until its plan is approved, for a custom stage beside its file until that
  is approved, for the curator beside the Learnings item until the task merges, then for the review agent; every
  other agent's run is read there as the record of what it did.

  The page owns what the components cannot: the subscriptions. A LiveComponent may not subscribe, so log lines
  arrive here and are forwarded to the conversation, and a saved output to the open item, with `send_update/2`.
  """
  use RailWeb, :live_view

  import RailWeb.Utils.AgentRuns
  import RailWeb.Utils.ChildStatus
  import RailWeb.Utils.CustomStageItem
  import RailWeb.Utils.HandleIssueEvent
  import RailWeb.Utils.IssueRelative
  import RailWeb.Utils.UpdateSubIssues

  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Learnings
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Learnings.Schemas.Observation
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DiffComment
  alias Rail.Pipeline.Schemas.FindingComment
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.ScreenComment
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Roles.Schemas.Role
  alias Rail.Scope
  alias Rail.Tools
  alias Rail.Users
  alias RailWeb.Live.CommentBody
  alias RailWeb.Live.CustomStage
  alias RailWeb.Live.DiffView
  alias RailWeb.Live.PlanStage
  alias RailWeb.Live.RunConversation
  alias RailWeb.Live.TaskActions
  alias RailWeb.Live.TaskDetail

  on_mount {RailWeb.UserAuth, {:require_tab, :issues}}
  on_mount {RailWeb.UserAuth, :require_github}

  @diff_refresh_ms 5_000

  @frame_interval_ms 250

  @items ["issue", "plan", "children", "comments", "findings", "fix_plan", "diff", "screens", "demo", "browser"]
  @plan_closed "Only Plan, the engineer and the review agent take messages, each while the task is at its stage. This is a record of what this agent did."
  @learnings_closed "This task is merged, so this conversation is closed."

  @agents [:plan, :engineer, :qa, :review, :demo, :review_lead]

  @issue_events ["assign", "filter_assignees", "draft_comment", "comment", "edit_issue", "remove_relation"]

  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:task, nil)
      |> assign(:task_id, nil)
      |> assign(:page_title, "Task")
      |> assign(:current_section, :tasks)
      |> assign(:item, nil)
      |> assign(:agent, nil)
      |> assign(:round, nil)
      |> assign(:finding, nil)
      |> assign(:comment, nil)
      |> assign(:url_finding, nil)
      |> assign(:url_comment, nil)
      |> assign(:plan_run, nil)
      |> assign(:rounds, [])
      |> assign(:review_run, nil)
      |> assign(:chat_run, nil)
      |> assign(:chat_questions, 0)
      |> assign(:agents, [])
      |> assign(:stage_run, nil)
      |> assign(:line, nil)
      |> assign(:conversation_run, nil)
      |> assign(:sidebar_run, nil)
      |> assign(:sidebar_closed, false)
      |> assign(:sidebar_closed_reason, @plan_closed)
      |> assign(:beside, false)
      |> assign(:diff_refreshed_at, nil)
      |> assign(:approvable, false)
      |> assign(:issue, nil)
      |> assign(:blockers, nil)
      |> assign(:blockers_for, nil)
      |> assign(:assignees, [])
      |> assign(:assignee_query, "")
      |> assign(:comment_nonce, %{})
      |> assign(:subscribed_run_ids, MapSet.new())
      |> assign(:watched_browser, nil)
      |> assign(:review_browser, nil)
      |> assign(:watched_comments_task_id, nil)
      |> assign(:watched_outputs_task_id, nil)
      |> assign(:frame_window_open?, false)
      |> assign(:held_frame, nil)
      |> assign(:awaited_frame, nil)
      |> assign(:roles_map, %{})
      |> assign(:round_questions, [])
      |> assign(:conversation_questions, [])
      |> assign(:suggestions, %{})
      |> assign(:discard_open, false)
      |> assign(:coderabbit_open, false)
      |> assign(:coderabbit_reviews, [])
      |> assign(:coderabbit_error, nil)
      |> assign(:discarding, false)
      |> assign(:discard_error, nil)
      |> assign(:discard_choice, :discard)
      |> assign(:discard_had_runs, false)
      |> assign(:discard_stopped, false)
      |> assign(:focus_file, nil)
      |> assign(:url_id, nil)
      |> assign(:child, nil)
      |> assign(:parent, nil)
      |> assign(:statuses, [])
      |> assign(:family_ids, MapSet.new())
      |> assign(:family_issue_ids, MapSet.new())
      |> assign(:watching_issues, false)
      |> assign(:show_switcher, false)
      |> assign(:header_status, nil)
      |> assign(:child_of, nil)
      |> assign(:split_points, nil)
      |> assign(:show_discard, false)
      |> assign(:show_back_to_plan, false)
      |> assign(:viewer_owns, false)
      |> assign(:plan_tab, nil)

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")
      Phoenix.PubSub.subscribe(Rail.PubSub, "workflows")
      Phoenix.PubSub.subscribe(Rail.PubSub, "learnings")
      Phoenix.PubSub.subscribe(Rail.PubSub, "cycles")
    end

    {:ok, socket}
  end

  def handle_params(%{"id" => task_id} = params, _uri, socket) do
    url = %{url_id: task_id, child: params["child"], focus_file: params["file"]}
    opened = %{item: params["item"], agent: params["agent"], round: params["round"]}
    same_task? = socket.assigns.task != nil and Map.take(socket.assigns, Map.keys(url)) == url

    socket =
      cond do
        same_task? and Map.take(socket.assigns, Map.keys(opened)) == opened ->
          socket |> assign(:finding, params["finding"]) |> assign(:comment, params["comment"])

        same_task? ->
          socket
          |> assign(:item, params["item"])
          |> assign(:agent, params["agent"])
          |> assign(:round, params["round"])
          |> assign(:finding, params["finding"])
          |> assign(:comment, params["comment"])
          |> apply_task(socket.assigns.task)

        true ->
          socket
          |> assign(:url_id, task_id)
          |> assign(:task_id, task_id)
          |> assign(:child, params["child"])
          |> assign(:item, params["item"])
          |> assign(:agent, params["agent"])
          |> assign(:round, params["round"])
          |> assign(:finding, params["finding"])
          |> assign(:comment, params["comment"])
          |> assign(:url_finding, params["finding"])
          |> assign(:url_comment, params["comment"])
          |> assign(:focus_file, params["file"])
          |> refresh_task()
      end

    {:noreply, socket}
  end

  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_section={@current_section}
      current_scope={@current_scope}
      attention_count={@attention_count}
      triage_count={@triage_count}
      support_count={@support_count}
      current_project_id={@current_project_id}
      projects={@projects}
      theme={@theme}
      show_project_switcher={@show_project_switcher}
      lost_backends={@lost_backends}
    >
      <div id="task-page" data-qa="task-page" class="contents">
        <div
          :if={@task == nil}
          id="task-cleaned-up"
          data-qa="task-cleaned-up"
          class="flex flex-col items-center justify-center min-h-[300px] text-center p-8 bg-white dark:bg-slate-900 rounded-xl border border-slate-200 dark:border-slate-700 shadow-xs"
        >
          <p class="text-base font-medium text-slate-500 dark:text-slate-400">
            This task was discarded or its issue was deleted.
          </p>
        </div>

        <.live_component
          :if={@task != nil}
          module={TaskDetail}
          id="task-detail"
          task={@task}
          run={@review_run}
          stage_run={@stage_run}
          line={@line}
          status={@header_status}
          approvable={@approvable}
          questions={@chat_questions}
          split={@parent != nil}
          split_parent={@parent != nil and @parent.id == @task.id}
          current_scope={@current_scope}
          url_item={@item}
          url_round={@round}
          url_finding={@url_finding}
          url_comment={@url_comment}
          url_file={@focus_file}
        >
          <:breadcrumb :if={@show_switcher}>
            <.child_switcher
              statuses={@statuses}
              current_id={@task.id}
              parent={@parent}
              viewer_owns={@viewer_owns}
            />
          </:breadcrumb>
          <:actions>
            <span
              :if={@split_points}
              id="split-points"
              class="text-sm text-slate-500 dark:text-slate-400"
            >
              {@split_points}
            </span>
            <.claim_button task={@task} />
            <.discard_button :if={@show_discard} />
            <.live_component
              module={TaskActions}
              id="task-actions"
              task={@task}
              rounds={@rounds}
              current_scope={@current_scope}
            />
          </:actions>
          <:issue>
            <.issue_view
              :if={@issue != nil}
              issue={@issue}
              current_scope={@current_scope}
              assignees={@assignees}
              assignee_query={@assignee_query}
              comment_nonce={@comment_nonce}
              show_task={false}
              owner_editable={@task.parent_task_id == nil}
              blockers={@blockers}
              sub_issue_controls
            />
          </:issue>
          <:plan>
            <.live_component
              module={PlanStage}
              id="plan-stage"
              current_scope={@current_scope}
              task={@task}
              run={@plan_run}
              chat_run={@chat_run}
              stage_run={@stage_run}
              line={@line}
              approvable={@task.stage == :plan and not Run.running?(@plan_run)}
              status={@header_status}
              child_of={@child_of}
              tab={@plan_tab}
            />
          </:plan>
          <:conversation>
            <.agent_picker
              :if={@open_item in [:plan, :fix_plan]}
              agents={@agents}
              picked={@conversation_run}
              chat_run={@chat_run}
            />
            <.conversation_sidebar
              compact={not @beside}
              task={@task}
              current_scope={@current_scope}
              roles_map={@roles_map}
              questions={@conversation_questions}
              round_questions={@round_questions}
              suggestions={@suggestions}
              conversation_run={@sidebar_run}
              closed={@sidebar_closed}
              closed_reason={@sidebar_closed_reason}
              review_pane={match?(%Run{role: %Role{stage: :review_lead}}, @sidebar_run)}
            />
          </:conversation>
          <:children>
            <.split_board :if={@parent} statuses={@statuses} parent_id={@parent.id} />
          </:children>
        </.live_component>
      </div>
    </Layouts.app>

    <.coderabbit_dialog
      :if={@coderabbit_open and @task != nil}
      task={@task}
      reviews={@coderabbit_reviews}
      login={@current_scope.user && @current_scope.user.login}
      error={@coderabbit_error}
    />

    <.discard_dialog
      :if={@discard_open and @task != nil}
      task={@task}
      discarding={@discarding}
      error={@discard_error}
      stopped={@discard_stopped}
      choice={@discard_choice}
      back_to_plan={@show_back_to_plan}
    />
    """
  end

  def handle_event(event, params, socket) when event in @issue_events do
    {:noreply, handle_issue_event(event, params, socket, &refresh_task/1)}
  end

  def handle_event("pick_agent", %{"agent" => agent}, socket) do
    {:noreply, push_patch(socket, to: task_path(socket, item: "plan", agent: agent))}
  end

  def handle_event("open_discard", _params, socket) do
    socket =
      socket
      |> assign(:discard_open, true)
      |> assign(:discard_error, nil)
      |> assign(:discard_stopped, false)
      |> assign(:discard_choice, :discard)

    {:noreply, socket}
  end

  def handle_event("open_coderabbit", _params, socket) do
    socket =
      socket
      |> assign(:coderabbit_open, true)
      |> assign(:coderabbit_error, nil)
      |> assign(:coderabbit_reviews, Pipeline.list_coderabbit_reviews(socket.assigns.task))

    {:noreply, socket}
  end

  def handle_event("close_coderabbit", _params, socket) do
    socket =
      socket
      |> assign(:coderabbit_open, false)
      |> assign(:coderabbit_error, nil)

    {:noreply, socket}
  end

  def handle_event("request_coderabbit", _params, socket) do
    %{current_scope: scope, task: task} = socket.assigns

    case Pipeline.request_coderabbit_review(scope, task) do
      {:ok, _review} ->
        socket = socket |> assign(:coderabbit_open, false) |> refresh_task()
        {:noreply, socket}

      {:error, reason} ->
        socket =
          socket
          |> assign(:coderabbit_error, coderabbit_error(reason))
          |> assign(:coderabbit_reviews, Pipeline.list_coderabbit_reviews(task))

        {:noreply, socket}
    end
  end

  def handle_event("pick_discard", _params, %{assigns: %{discarding: true}} = socket), do: {:noreply, socket}

  def handle_event("pick_discard", %{"choice" => "plan"}, %{assigns: %{show_back_to_plan: true}} = socket),
    do: {:noreply, pick(socket, :plan)}

  def handle_event("pick_discard", _params, socket), do: {:noreply, pick(socket, :discard)}

  def handle_event("close_discard", _params, %{assigns: %{discarding: true}} = socket), do: {:noreply, socket}

  def handle_event("close_discard", _params, socket) do
    socket =
      socket
      |> assign(:discard_open, false)
      |> assign(:discard_error, nil)

    {:noreply, socket}
  end

  def handle_event("discard", _params, %{assigns: %{discarding: true}} = socket), do: {:noreply, socket}

  def handle_event("discard", _params, socket) do
    %{current_scope: scope, task: task, discard_choice: choice} = socket.assigns

    socket =
      socket
      |> assign(:discarding, true)
      |> assign(:discard_error, nil)
      |> assign(:discard_had_runs, Enum.any?(task.runs, &(Run.running?(&1) or Run.state(&1) == :blocked)))
      |> start_async(:discard, fn ->
        action = Elixir.Task.Supervisor.async_nolink(Rail.TaskSupervisor, fn -> act(choice, scope, task) end)
        {choice, Elixir.Task.await(action, :infinity)}
      end)

    {:noreply, socket}
  end

  def handle_event("claim", _params, socket) do
    socket =
      case Issues.claim_issue(socket.assigns.current_scope, socket.assigns.task.issue) do
        {:ok, issue} ->
          {:ok, _children} = Pipeline.share_owner_with_children(issue)
          socket

        {:error, reason} ->
          put_flash(socket, :error, claim_error(reason))
      end

    {:noreply, refresh_task(socket)}
  end

  def handle_info({:run_events, run_id, events}, socket) do
    queued = queued_run_events([{run_id, events}])

    for {run_id, batches} <- Enum.group_by(queued, &elem(&1, 0), &elem(&1, 1)),
        MapSet.member?(socket.assigns.subscribed_run_ids, run_id) do
      send_update(RunConversation, id: "run-conversation", run_id: run_id, appended_events: Enum.concat(batches))
    end

    typed? = Enum.any?(queued, fn {_run_id, batch} -> Enum.any?(batch, &String.starts_with?(&1.line, "[human:")) end)
    if typed?, do: reload_comments(socket)

    socket = refresh_diff(socket)

    {:noreply, socket}
  end

  def handle_info({:browser_frame, task_id, name, data}, socket) do
    if socket.assigns.watched_browser == "browser:#{task_id}:#{name}",
      do: {:noreply, show_frame(socket, data)},
      else: {:noreply, socket}
  end

  def handle_info({:browser_action, _task_id, _name, _kind}, socket), do: {:noreply, socket}

  def handle_info(:frame_window_closed, socket) do
    case socket.assigns.held_frame do
      data when is_binary(data) -> {:noreply, push_frame(assign(socket, :held_frame, nil), data)}
      nil -> {:noreply, assign(socket, :frame_window_open?, false)}
    end
  end

  def handle_info({:diff_comments_changed, task_id}, socket) do
    with %{open_item: :diff, task_id: ^task_id} <- socket.assigns do
      send_update(DiffView, id: "diff-view", reload_comments: true)
    end

    {:noreply, reload_review_comments(socket, task_id)}
  end

  def handle_info({:comment_reads_changed, task_id}, socket) do
    if socket.assigns.task_id == task_id, do: reload_comments(socket)
    {:noreply, socket}
  end

  def handle_info({:screen_comments_changed, task_id}, socket) do
    {:noreply, reload_review_comments(socket, task_id)}
  end

  def handle_info({:finding_comments_changed, task_id}, socket) do
    {:noreply, reload_review_comments(socket, task_id)}
  end

  def handle_info({:review_tray, tray}, socket) do
    send_update(RunConversation, id: "run-conversation", review_tray: tray)
    {:noreply, socket}
  end

  def handle_info({event, key}, socket) when event in [:open_review_finding, :open_review_screen] do
    opened = if event == :open_review_finding, do: [open_finding: key], else: [open_screen: key]
    send_update(TaskDetail, [id: "task-detail"] ++ opened)
    {:noreply, socket}
  end

  def handle_info({:plan_comments_changed, task_id}, socket) do
    with %{task_id: ^task_id, open_item: item} <- socket.assigns do
      if item == :plan, do: send_update(PlanStage, id: "plan-stage", reload_comments: true)
      if is_binary(item), do: send_update(CustomStage, id: "custom-#{item}", reload_comments: true)

      if item in [:fix_plan, :comments] or match?(%Task{stage: :custom}, socket.assigns.task),
        do: send_update(TaskDetail, id: "task-detail", reload: true)

      send_update(RunConversation, id: "run-conversation", reload_plan_comments: true)
      send_update(TaskActions, id: "task-actions")
    end

    {:noreply, socket}
  end

  def handle_info({:update_comment, comment, body, id}, socket) do
    %{current_scope: scope} = socket.assigns
    attrs = %{"body" => body}

    saved =
      case comment do
        %PlanComment{} -> Pipeline.update_plan_comment(scope, comment, attrs)
        %DiffComment{} -> Pipeline.update_diff_comment(scope, comment, attrs)
        %FindingComment{} -> Pipeline.update_finding_comment(scope, comment, attrs)
        %ScreenComment{} -> Pipeline.update_screen_comment(scope, comment, attrs)
      end

    send_update(CommentBody, id: id, saved: saved)
    {:noreply, socket}
  end

  def handle_info({:plan_comments_lifted, ids}, socket) do
    send_update(RunConversation, id: "run-conversation", lifted_plan_comments: ids)
    {:noreply, socket}
  end

  def handle_info({:open_plan, opts}, socket) do
    socket = assign(socket, :plan_tab, opts[:tab])

    socket =
      if opts[:agent],
        do: push_patch(socket, to: task_path(socket, item: "plan", agent: opts[:agent]), replace: true),
        else: socket

    send_update(TaskDetail, id: "task-detail", open_plan: if(opts[:tab], do: "1"))
    {:noreply, socket}
  end

  def handle_info({:plan_round, round}, socket) do
    path = task_path(socket, item: "plan", round: round, agent: socket.assigns.agent)
    socket = socket |> assign(:plan_tab, nil) |> push_patch(to: path, replace: true)
    {:noreply, socket}
  end

  def handle_info({:review_item, item}, socket) do
    agent = if item in [:plan, :fix_plan], do: socket.assigns.agent
    path = task_path(socket, item: to_string(item), agent: agent)
    socket = socket |> assign(:plan_tab, nil) |> push_patch(to: path, replace: true)
    {:noreply, socket}
  end

  def handle_info({:review_finding, key, comment}, %{assigns: assigns} = socket)
      when {key, comment} != {assigns.finding, assigns.comment} do
    %{item: item, agent: agent, round: round} = assigns
    path = task_path(socket, item: item, agent: agent, round: round, finding: key, comment: comment)
    {:noreply, push_patch(socket, to: path, replace: true)}
  end

  def handle_info({:review_finding, _key, _comment}, socket), do: {:noreply, socket}

  def handle_info({:watch_browser, _name}, %{assigns: %{task: nil}} = socket), do: {:noreply, socket}

  def handle_info({:watch_browser, name}, socket) do
    socket = assign(socket, :review_browser, name)
    {:noreply, watch_browser(socket, socket.assigns.task, socket.assigns.open_item)}
  end

  def handle_info({:browser_closed, task_id, name}, socket) do
    if socket.assigns.watched_browser == "browser:#{task_id}:#{name}", do: reload_stage(socket)
    {:noreply, socket}
  end

  def handle_info({:run_changed, _run_id}, socket) do
    {:noreply, refresh_task(socket)}
  end

  def handle_info({:os_process_finished, _run, _outcome}, socket) do
    socket = refresh_task(socket)
    reload_stage(socket)

    {:noreply, socket}
  end

  def handle_info({:pipeline_changed, task_id}, %{assigns: %{task_id: task_id}} = socket) do
    socket = refresh_task(socket)
    reload_comments(socket)
    send_update(TaskActions, id: "task-actions")
    {:noreply, socket}
  end

  def handle_info({:pipeline_changed, task_id}, socket) do
    update_sub_issues(socket.assigns.issue, changed_task_id: task_id)

    if MapSet.member?(socket.assigns.family_ids, task_id),
      do: {:noreply, refresh_task(socket)},
      else: {:noreply, socket}
  end

  def handle_info(
        {:workflows_changed, project_id},
        %{assigns: %{task: %Task{project_id: project_id, issue: %Issue{workflow_id: workflow_id}}}} = socket
      )
      when is_binary(workflow_id) do
    {:noreply, refresh_task(socket)}
  end

  def handle_info({:workflows_changed, _project_id}, socket), do: {:noreply, socket}

  def handle_info({:learnings_changed, project_id}, %{assigns: %{task: %Task{project_id: project_id} = task}} = socket) do
    send_update(TaskDetail, id: "task-detail", reload_learnings: true)
    send_update(TaskActions, id: "task-actions", task: task)
    if socket.assigns.open_item == :plan, do: send_update(PlanStage, id: "plan-stage", reload_rules: true)
    {:noreply, socket}
  end

  def handle_info({:learnings_changed, _another_project}, socket), do: {:noreply, socket}

  def handle_info({event, issue_id}, socket) when event in [:issue_changed, :issue_created] do
    %{family_issue_ids: family, issue: issue, blockers: blockers} = socket.assigns
    update_sub_issues(issue, changed_issue_id: issue_id)

    cond do
      event == :issue_changed and MapSet.member?(family, issue_id) ->
        {:noreply, refresh_task(socket)}

      issue != nil and issue_relative?(issue, blockers, issue_id) ->
        blocker_ids = for %{issue: %Issue{id: id}} <- (blockers && blockers.blocked_by ++ blockers.blocks) || [], do: id
        socket = load_issue(socket, socket.assigns.task)

        cond do
          is_nil(socket.assigns.issue) -> {:noreply, refresh_task(socket)}
          issue_id == issue.id or issue_id in blocker_ids -> {:noreply, read_blockers(socket, true)}
          true -> {:noreply, socket}
        end

      true ->
        {:noreply, socket}
    end
  end

  def handle_info({:issue_relations_changed, ids}, %{assigns: %{issue: %Issue{id: issue_id} = issue}} = socket) do
    update_sub_issues(issue, changed_relation_ids: ids)
    socket = if issue_id in ids, do: read_blockers(socket, true), else: socket
    {:noreply, socket}
  end

  def handle_info({:issue_relations_changed, _ids}, socket), do: {:noreply, socket}

  def handle_info(
        {:cycles_changed, project_id},
        %{assigns: %{task: %Task{project_id: project_id} = task, issue: %Issue{} = issue}} = socket
      ) do
    update_sub_issues(issue, reload_cycles: true)
    {:noreply, load_issue(socket, task)}
  end

  def handle_info({:cycles_changed, _other_project_or_no_issue}, socket), do: {:noreply, socket}

  def handle_info({event, _id}, socket) when event in [:issue_comments_changed] do
    {:noreply, socket}
  end

  def handle_info({:output_saved, task_id}, socket) do
    if socket.assigns.task_id == task_id, do: reload_stage(socket)

    {:noreply, socket}
  end

  def handle_info({:approvals_changed, task_id}, socket) do
    with %{task_id: ^task_id, task: %Task{}} <- socket.assigns do
      send_update(TaskActions, id: "task-actions", reload_approvals: true)
    end

    {:noreply, socket}
  end

  def handle_info(:task_changed, socket) do
    {:noreply, refresh_task(socket)}
  end

  def handle_info(:round_already_sent, socket) do
    socket =
      socket
      |> put_flash(:error, "This round was already sent, so its answers can no longer be changed.")
      |> refresh_task()

    {:noreply, socket}
  end

  def handle_async(:discard, {:ok, {:discard, {:ok, %Task{issue_id: issue_id}}}}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/issues/#{issue_id}")}
  end

  def handle_async(:discard, {:ok, {:plan, {:ok, %Task{id: id}}}}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/tasks/#{id}?item=plan")}
  end

  def handle_async(:discard, {:ok, {choice, {:error, reason}}}, socket) do
    stopped = socket.assigns.discard_had_runs and after_stops?(reason)

    socket =
      socket
      |> assign(:discarding, false)
      |> assign(:discard_stopped, stopped)
      |> assign(:discard_error, discard_error(choice, reason, stopped))
      |> refresh_task()

    {:noreply, socket}
  end

  def handle_async(:discard, {:exit, _reason}, socket) do
    socket =
      socket
      |> assign(:discarding, false)
      |> assign(:discard_error, discard_error(socket.assigns.discard_choice, :crashed, false))
      |> assign(:discard_stopped, false)
      |> refresh_task()

    {:noreply, socket}
  end

  def handle_async({:held_frame, topic}, {:ok, "" <> data}, %{assigns: %{awaited_frame: topic}} = socket),
    do: {:noreply, show_frame(socket, data)}

  def handle_async({:held_frame, _topic}, _none_or_stale, socket), do: {:noreply, socket}

  def handle_async(:blockers, {:ok, {issue_id, blockers}}, %{assigns: %{issue: %Issue{id: issue_id}}} = socket),
    do: {:noreply, assign(socket, :blockers, blockers)}

  def handle_async(:blockers, _stale_or_failed, socket), do: {:noreply, socket}

  attr :task, :any, required: true

  defp claim_button(assigns) do
    ~H"""
    <button
      :if={
        @task.cleaned_up_at == nil and @task.issue.owner_user_id == nil and
          @task.parent_task_id == nil
      }
      type="button"
      id="claim-task"
      data-qa="claim_task"
      phx-click="claim"
      class="px-4 py-2 rounded-lg bg-blue-600 dark:bg-blue-500 text-sm font-semibold text-white hover:opacity-90 cursor-pointer"
    >
      Claim
    </button>
    """
  end

  defp discard_button(assigns) do
    ~H"""
    <button
      type="button"
      id="discard-task"
      data-qa="discard_task"
      phx-click="open_discard"
      class="shrink-0 inline-flex items-center gap-1.5 px-4 py-2 rounded-lg border border-red-300 dark:border-red-800 text-sm font-semibold text-red-600 dark:text-red-400 hover:bg-red-50 dark:hover:bg-red-950 cursor-pointer focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500"
    >
      <.icon name="pi-trash-bold" class="size-[15px]" /> Discard
    </button>
    """
  end

  attr :agents, :list,
    required: true,
    doc: "`%{key:, name:, run:}` for each agent's latest run on the task, one a platform, in the order a task meets them"

  attr :picked, :any, required: true
  attr :chat_run, :any, required: true

  defp agent_picker(assigns) do
    ~H"""
    <nav
      :if={length(@agents) > 1}
      id="conversation-agents"
      aria-label="Agents"
      class="flex items-center gap-1 overflow-x-auto px-4 py-2 border-b border-slate-200 dark:border-slate-700"
    >
      <button
        :for={%{key: key, name: name, run: run} <- @agents}
        type="button"
        id={"conversation-agent-#{key}"}
        data-qa="conversation_agent"
        aria-current={to_string(@picked != nil and run.id == @picked.id)}
        phx-click="pick_agent"
        phx-value-agent={key}
        class={[
          "shrink-0 inline-flex items-center gap-1.5 px-2.5 py-1 rounded-md text-xs font-semibold cursor-pointer",
          (@picked != nil and run.id == @picked.id) &&
            "bg-blue-50 dark:bg-blue-950/40 text-blue-800 dark:text-blue-200 ring-1 ring-blue-200 dark:ring-blue-800",
          (@picked == nil or run.id != @picked.id) &&
            "text-slate-600 dark:text-slate-300 hover:bg-slate-100 dark:hover:bg-slate-800/60"
        ]}
      >
        <span
          :if={Run.running?(run)}
          data-qa="conversation_agent_running"
          class="size-1.5 rounded-full bg-green-500 motion-safe:animate-pulse"
        />
        {name}
        <.icon :if={@chat_run != nil and run.id == @chat_run.id} name="pi-chat-text" class="size-3.5" />
      </button>
    </nav>
    """
  end

  attr :task, :any, required: true
  attr :roles_map, :map, required: true
  attr :questions, :list, required: true, doc: "every question the conversation's run asked"
  attr :round_questions, :list, required: true
  attr :suggestions, :map, required: true
  attr :conversation_run, :any, required: true
  attr :current_scope, Scope, required: true
  attr :closed, :boolean, default: false
  attr :closed_reason, :string, default: "The plan is approved, so this conversation is closed."
  attr :review_pane, :boolean, default: false
  attr :compact, :boolean, default: false

  defp conversation_sidebar(assigns) do
    ~H"""
    <.live_component
      module={RunConversation}
      id="run-conversation"
      task={@task}
      runs={@task.runs || []}
      stage_run={@conversation_run}
      roles_map={@roles_map}
      current_scope={@current_scope}
      closed={@closed}
      closed_reason={@closed_reason}
      review_pane={@review_pane}
      compact={@compact}
      questions={@questions}
      round_questions={@round_questions}
      suggestions={@suggestions}
    />
    """
  end

  defp reload_review_comments(socket, task_id) do
    with %{task_id: ^task_id, task: %Task{}} <- socket.assigns do
      send_update(TaskDetail, id: "task-detail", reload: true)
      send_update(TaskDetail, id: "task-detail", reload_comments: true)
      send_update(RunConversation, id: "run-conversation", reload_review_comments: true)
    end

    socket
  end

  defp reload_comments(socket) do
    if match?(%{task: %Task{}}, socket.assigns),
      do: send_update(TaskDetail, id: "task-detail", reload_comments: true)
  end

  defp reload_stage(socket) do
    with %{task: %Task{} = task, open_item: item} <- socket.assigns do
      send_update(TaskDetail, id: "task-detail", reload: true)
      if item == :plan, do: send_update(PlanStage, id: "plan-stage", task: task)
      if is_binary(item), do: send_update(CustomStage, id: "custom-#{item}", reload: true)
      if item == :diff, do: send_update(DiffView, id: "diff-view", reload: true)
    end

    :ok
  end

  defp refresh_diff(%{assigns: %{open_item: :diff, task: %Task{}}} = socket) do
    now = System.monotonic_time(:millisecond)

    if due?(socket.assigns.diff_refreshed_at, now) do
      send_update(DiffView, id: "diff-view", reload: true)
      assign(socket, :diff_refreshed_at, now)
    else
      socket
    end
  end

  defp refresh_diff(socket), do: socket

  defp queued_run_events(batches) do
    receive do
      {:run_events, run_id, events} -> queued_run_events([{run_id, events} | batches])
    after
      0 -> Enum.reverse(batches)
    end
  end

  defp due?(nil, _now), do: true
  defp due?(last, now), do: now - last >= @diff_refresh_ms

  defp refresh_task(socket) do
    with {:ok, task} <- Pipeline.get_task(socket.assigns.url_id),
         true <- Scope.can_access_project?(socket.assigns.current_scope, task.project_id) do
      socket
      |> show_task(task)
      |> follow_back_to_plan(socket.assigns.task, task)
    else
      _missing ->
        socket |> assign(:task, nil) |> assign(:issue, nil) |> assign(:blockers, nil) |> assign(:blockers_for, nil)
    end
  end

  defp follow_back_to_plan(%{assigns: %{discarding: true}} = socket, _was, _task), do: socket

  defp follow_back_to_plan(socket, %Task{id: id, stage: :custom} = was, %Task{id: id, stage: :plan}) do
    after_plan = was.issue |> Issue.calculate_stages() |> Enum.drop_while(&(&1 != :plan))
    if Task.current_stage(was) in after_plan, do: push_navigate(socket, to: ~p"/tasks/#{id}?item=plan"), else: socket
  end

  defp follow_back_to_plan(socket, %Task{id: id, stage: was}, %Task{id: id, stage: :plan})
       when was in [:engineer, :review, :finalize], do: push_navigate(socket, to: ~p"/tasks/#{id}?item=plan")

  defp follow_back_to_plan(socket, _was, _task), do: socket

  defp show_task(socket, %Task{parent_task_id: parent_id, issue: issue}) when is_binary(parent_id) do
    params = [
      child: issue.identifier,
      item: socket.assigns.item,
      agent: socket.assigns.agent,
      round: socket.assigns.round,
      file: socket.assigns.focus_file,
      finding: socket.assigns.finding,
      comment: socket.assigns.comment
    ]

    params = Enum.reject(params, fn {_key, value} -> is_nil(value) end)
    push_patch(socket, to: ~p"/tasks/#{parent_id}?#{params}")
  end

  defp show_task(socket, %Task{} = task) do
    children =
      Pipeline.list_tasks(
        parent_task_id: task.id,
        include_cleaned_up: true,
        preload: [:project, :issue, :marked_ready_by, :merged_by, :coderabbit_reviews, runs: [:role, :questions]]
      )

    shown = Enum.find(children, task, &(&1.issue.identifier == socket.assigns.child))

    socket
    |> assign(:parent, if(children != [], do: Map.put(task, :children, children)))
    |> assign(:statuses, Enum.map(children, &child_status(&1, children)))
    |> assign(:task_id, shown.id)
    |> watch_family(task, children)
    |> load_assignees(shown)
    |> apply_task(shown)
    |> watch_diff_comments(shown)
    |> watch_outputs(shown)
  end

  defp watch_family(socket, %Task{} = parent, children) do
    if connected?(socket) and children != [] and not socket.assigns.watching_issues do
      Phoenix.PubSub.subscribe(Rail.PubSub, "issues")
    end

    socket
    |> assign(:family_ids, MapSet.new([parent | children], & &1.id))
    |> assign(:family_issue_ids, MapSet.new(children, & &1.issue_id))
    |> assign(:watching_issues, socket.assigns.watching_issues or (connected?(socket) and children != []))
  end

  defp load_assignees(%{assigns: %{task: %Task{project_id: project_id}}} = socket, %Task{project_id: project_id}),
    do: socket

  defp load_assignees(socket, %Task{} = task),
    do: assign(socket, :assignees, Users.list_assignable_users(project_id: task.project_id))

  defp apply_task(socket, %Task{} = task) do
    roles = if task.project_id, do: Rail.Roles.list_roles(task.project_id), else: []
    runs = role_runs(roles, task)
    rounds = Pipeline.list_rounds(task)
    task = %{task | rounds: rounds}
    back_to_plan = discardable?(task) and task.stage != :plan and match?(%Round{plan: "" <> _plan}, List.first(rounds))

    socket
    |> assign(:task, task)
    |> assign(:page_title, task.issue.title)
    |> assign(:roles_map, Map.new(roles, &{&1.id, &1}))
    |> assign(:open_item, kept_item(socket.assigns, task) || open_item(socket.assigns.item, task, socket.assigns.parent))
    |> assign(:rounds, rounds)
    |> assign_runs(runs, task)
    |> assign_sidebar(runs, task)
    |> assign_questions(task)
    |> assign_family(task)
    |> assign(:show_discard, discardable?(task))
    |> assign(:show_back_to_plan, back_to_plan)
    |> assign(:discard_choice, if(back_to_plan, do: socket.assigns.discard_choice, else: :discard))
    |> assign(:subscribed_run_ids, sync_run_subscriptions(socket, task.runs))
    |> assign_watched_browser(task)
    |> load_issue(task)
  end

  defp assign_runs(socket, runs, %Task{} = task) do
    chat_run =
      case task.stage do
        :plan -> runs[:plan]
        :custom -> runs[Task.current_stage(task)]
        :engineer -> runs[:engineer]
        _later -> runs[:review_lead]
      end

    agents = agent_runs(task.runs, @agents)

    picked =
      Enum.find_value(agents, &(&1.key == socket.assigns.agent && &1.run)) ||
        Enum.find_value(runs, fn {stage, run} -> (is_atom(stage) and to_string(stage) == socket.assigns.agent) && run end)

    stage_run = stage_run(runs, agents, task)

    socket
    |> assign(:plan_run, runs[:plan])
    |> assign(:review_run, runs[:review_lead])
    |> assign(:chat_run, chat_run)
    |> assign(:agents, agents)
    |> assign(:stage_run, stage_run)
    |> assign(:line, line(stage_run))
    |> assign(:conversation_run, picked || chat_run || runs |> Map.values() |> List.last())
    |> assign(:approvable, task.stage == :review and not Run.running?(runs[:review_lead]))
  end

  defp assign_sidebar(socket, runs, %Task{} = task) do
    %{open_item: item, conversation_run: picked, chat_run: chat_run} = socket.assigns

    custom = custom_stage_item(task.issue, item)

    {run, closed, reason} =
      cond do
        custom != nil ->
          run = runs[{:custom, custom.name}]
          closed = run != nil and not Task.works_stage?(task, run.role)
          {run, closed, "#{custom.name} was approved, so this conversation is closed."}

        item in [:plan, :fix_plan] ->
          {picked, picked != nil and picked != chat_run, @plan_closed}

        item == :learnings ->
          {runs[:curator], task.merged_at != nil, @learnings_closed}

        true ->
          {chat_run, false, @plan_closed}
      end

    socket
    |> assign(:beside, item in [:plan, :fix_plan, :learnings] or is_binary(item))
    |> assign(:sidebar_run, run)
    |> assign(:sidebar_closed, closed)
    |> assign(:sidebar_closed_reason, reason)
  end

  defp assign_questions(socket, %Task{} = task) do
    %{chat_run: chat_run, sidebar_run: sidebar_run} = socket.assigns
    asked = Pipeline.list_questions(task, order_by: [asc: :inserted_at, asc: :id])
    round_questions = round_questions(asked, sidebar_run)

    socket
    |> assign(:chat_questions, Enum.count(asked, &((&1.status == :pending and chat_run) && &1.run_id == chat_run.id)))
    |> assign(:round_questions, round_questions)
    |> assign(:conversation_questions, run_questions(asked, sidebar_run))
    |> assign(:suggestions, suggestions(round_questions))
  end

  defp suggestions(round_questions) do
    case for(%{suggested_learning_id: id} <- round_questions, is_binary(id), do: id) do
      [] ->
        %{}

      ids ->
        {:ok, rules} = Learnings.list_learnings(ids: Enum.uniq(ids), sources: true)
        rules = Map.new(rules, &{&1.id, &1})

        for %{suggested_learning_id: id} = question <- round_questions,
            rule = rules[id],
            source = Enum.find(rule.observations, &(&1.source_kind == :answer)),
            into: %{} do
          {question.id,
           %{
             answer: Learning.calculate_answer(rule, rule.observations),
             by: Observation.actor_label(source),
             identifier: source.task && source.task.issue.identifier,
             task_id: source.task_id,
             date: source.inserted_at
           }}
        end
    end
  end

  defp load_issue(socket, %Task{} = task) do
    preload = [
      :project,
      :owner_user,
      :parent,
      :links,
      children: :task,
      task: [runs: :role],
      comments: [:author_user, replies: :author_user]
    ]

    case socket.assigns.open_item do
      :issue ->
        socket
        |> assign(:issue, read_issue(task.issue_id, preload))
        |> watch_issues()
        |> read_blockers(false)

      _other_item ->
        socket
        |> assign(:issue, nil)
        |> assign(:blockers, nil)
        |> assign(:blockers_for, nil)
    end
  end

  defp watch_issues(%{assigns: %{watching_issues: false}} = socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Rail.PubSub, "issues")
      assign(socket, :watching_issues, true)
    else
      socket
    end
  end

  defp watch_issues(socket), do: socket

  defp read_blockers(%{assigns: %{issue: %Issue{id: id}, blockers_for: id}} = socket, false), do: socket

  defp read_blockers(%{assigns: %{issue: %Issue{} = issue, blockers_for: read_for}} = socket, _force) do
    if connected?(socket) do
      socket
      |> assign(:blockers, if(read_for == issue.id, do: socket.assigns.blockers))
      |> assign(:blockers_for, issue.id)
      |> start_async(:blockers, fn ->
        {issue.id, Map.get(Issues.get_blockers([issue]), issue.id, %{blocked_by: [], blocks: []})}
      end)
    else
      socket
    end
  end

  defp read_blockers(socket, _force), do: socket

  defp read_issue(issue_id, preload) do
    case Issues.get_issue(issue_id, preload: preload) do
      {:ok, issue} -> issue
      {:error, :not_found} -> nil
    end
  end

  defp kept_item(%{item: nil, task: %Task{id: id}, open_item: item}, %Task{id: id}), do: item
  defp kept_item(_assigns, %Task{}), do: nil

  defp open_item(nil, %Task{id: id}, %Task{id: id}), do: :children

  defp open_item(nil, %Task{stage: :custom} = task, _parent),
    do: custom_stage_item(task.issue, Task.current_stage(task)).key

  defp open_item(nil, %Task{stage: :plan}, _parent), do: :plan
  defp open_item(nil, %Task{stage: :engineer}, _parent), do: :diff
  defp open_item(nil, %Task{}, _parent), do: :findings
  defp open_item("conversation", %Task{}, _parent), do: :plan
  defp open_item(item, %Task{}, _parent) when item in @items, do: String.to_existing_atom(item)

  defp open_item("learnings", %Task{runs: runs} = task, parent) do
    if Enum.any?(runs, &match?(%Run{role: %Role{stage: :curator}}, &1)),
      do: :learnings,
      else: open_item(nil, task, parent)
  end

  defp open_item("stage-" <> _number = item, %Task{} = task, parent) do
    case custom_stage_item(task.issue, item) do
      %{key: key} -> key
      nil -> open_item(nil, task, parent)
    end
  end

  defp open_item(_unknown, %Task{} = task, parent), do: open_item(nil, task, parent)

  defp role_runs(roles, %Task{runs: runs}) do
    for %Role{} = role <- roles, %Run{} = run <- [role_run(runs, role)], into: %{}, do: {role_key(role), run}
  end

  defp role_key(%Role{custom_stage: name}) when is_binary(name), do: {:custom, name}
  defp role_key(%Role{stage: stage}), do: stage

  defp stage_run(runs, agents, %Task{stage: :review}) do
    Enum.find_value(
      agents,
      &(&1.run.role.stage in [:qa, :review, :demo] and Run.running?(&1.run) and &1.run)
    ) || runs[:review_lead]
  end

  defp stage_run(runs, _agents, %Task{stage: :custom} = task), do: runs[Task.current_stage(task)]
  defp stage_run(runs, _agents, %Task{stage: stage}), do: runs[Task.role_stage(stage)]

  defp line(%Run{status: :waiting_for_usage} = run) do
    case Tools.get_usage_wait(run) do
      {:ok, wait} -> wait
      {:error, :not_waiting} -> nil
    end
  end

  defp line(%Run{} = run) do
    with :waiting <- Run.state(run),
         {:ok, line} <- Tools.get_waiting_process(run) do
      line
    else
      _not_in_line -> nil
    end
  end

  defp line(nil), do: nil

  defp role_run(runs, %Role{id: role_id}) do
    runs
    |> Enum.filter(&(&1.role_id == role_id))
    |> Enum.max_by(&(&1.started_at || &1.inserted_at), DateTime, fn -> nil end)
  end

  defp assign_family(%{assigns: %{parent: nil}} = socket, %Task{}) do
    socket
    |> assign(:show_switcher, false)
    |> assign(:header_status, nil)
    |> assign(:child_of, nil)
    |> assign(:split_points, nil)
  end

  defp assign_family(%{assigns: %{parent: %Task{id: id} = parent, statuses: statuses}} = socket, %Task{id: id}) do
    waiting = Enum.count(statuses, & &1.needs_attention)
    points = statuses |> Enum.map(&(&1.task.issue.estimate || 0)) |> Enum.sum()

    status =
      cond do
        waiting > 0 and viewer_owns?(socket, parent) ->
          %{
            label: "#{waiting} #{if waiting == 1, do: "child needs", else: "children need"} you",
            icon: "pi-arrows-split",
            class: "text-amber-700 dark:text-amber-300"
          }

        waiting > 0 ->
          %{
            label: "#{waiting} #{if waiting == 1, do: "child needs", else: "children need"} attention",
            icon: "pi-arrows-split",
            class: "text-slate-500 dark:text-slate-400"
          }

        parent.stage == :merged ->
          %{label: "Merged", icon: "pi-git-merge-fill", class: "text-emerald-600 dark:text-emerald-400"}

        true ->
          %{label: "Plan approved", icon: "pi-arrows-split", class: "text-slate-500 dark:text-slate-400"}
      end

    socket
    |> assign(:show_switcher, false)
    |> assign(:header_status, status)
    |> assign(:child_of, nil)
    |> assign(:split_points, if(points > 0, do: "#{points} #{if points == 1, do: "point", else: "points"}"))
  end

  defp assign_family(%{assigns: %{parent: %Task{} = parent, statuses: statuses}} = socket, %Task{id: id}) do
    status = Enum.find(statuses, &(&1.task.id == id))

    header_status =
      if status.state in [:waiting_on, :blocked_by_canceled],
        do: %{label: status.label, icon: status.icon, class: status.text_class}

    socket
    |> assign(:viewer_owns, viewer_owns?(socket, parent))
    |> assign(:show_switcher, true)
    |> assign(:header_status, header_status)
    |> assign(:child_of, %{
      parent: parent,
      position: status.task.split_position,
      total: split_total(statuses),
      waiting_on: status.waiting_on
    })
    |> assign(:split_points, nil)
  end

  defp viewer_owns?(socket, %Task{issue: issue}), do: issue.owner_user_id == socket.assigns.current_scope.user.id

  defp split_total(statuses), do: statuses |> Enum.map(& &1.task.split_position) |> Enum.max()

  defp task_path(socket, params) do
    {id, child} =
      case socket.assigns do
        %{parent: %Task{id: parent_id}, task: %Task{id: id, issue: issue}} when parent_id != id ->
          {parent_id, issue.identifier}

        %{url_id: url_id} ->
          {url_id, nil}
      end

    params = Enum.reject([child: child] ++ params, fn {_key, value} -> is_nil(value) end)
    ~p"/tasks/#{id}?#{params}"
  end

  defp round_questions(asked, %Run{id: run_id}) do
    Enum.filter(
      asked,
      &(&1.run_id == run_id and &1.delivered_at == nil and &1.status in [:pending, :answered, :dismissed])
    )
  end

  defp round_questions(_asked, nil), do: []

  defp run_questions(asked, %Run{id: run_id}), do: Enum.filter(asked, &(&1.run_id == run_id))
  defp run_questions(_asked, nil), do: []

  defp sync_run_subscriptions(socket, runs) do
    previous = socket.assigns.subscribed_run_ids
    current = MapSet.new(runs || [], & &1.id)

    if connected?(socket) do
      for id <- MapSet.difference(previous, current), do: Phoenix.PubSub.unsubscribe(Rail.PubSub, "run:#{id}")
      for id <- MapSet.difference(current, previous), do: Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{id}")
    end

    current
  end

  defp assign_watched_browser(socket, %Task{} = task), do: watch_browser(socket, task, socket.assigns.open_item)

  defp watch_browser(socket, %Task{id: task_id} = task, item) do
    watched = socket.assigns.watched_browser
    name = socket.assigns.review_browser
    wanted = if item == :browser and is_binary(name), do: "browser:#{task_id}:#{name}"

    if connected?(socket) and watched != wanted do
      if watched, do: Phoenix.PubSub.unsubscribe(Rail.PubSub, watched)
      if wanted, do: Phoenix.PubSub.subscribe(Rail.PubSub, wanted)
      socket = socket |> assign(:watched_browser, wanted) |> assign(:held_frame, nil)
      if wanted, do: show_held_frame(socket, task, name), else: assign(socket, :awaited_frame, nil)
    else
      socket
    end
  end

  defp show_held_frame(socket, %Task{} = task, name) do
    topic = "browser:#{task.id}:#{name}"

    socket
    |> assign(:awaited_frame, topic)
    |> start_async({:held_frame, topic}, fn -> Tools.get_browser_frame(task, name) end)
  end

  defp show_frame(socket, data) do
    socket = assign(socket, :awaited_frame, nil)
    if socket.assigns.frame_window_open?, do: assign(socket, :held_frame, data), else: push_frame(socket, data)
  end

  defp watch_diff_comments(socket, %Task{id: task_id}) do
    watched = socket.assigns.watched_comments_task_id
    user_id = socket.assigns.current_scope.user.id

    if connected?(socket) and watched != task_id do
      if watched, do: Phoenix.PubSub.unsubscribe(Rail.PubSub, "diff_comments:#{watched}")
      if watched, do: Phoenix.PubSub.unsubscribe(Rail.PubSub, "diff_comments:#{watched}:#{user_id}")
      if watched, do: Phoenix.PubSub.unsubscribe(Rail.PubSub, "plan_comments:#{watched}:#{user_id}")
      if watched, do: Phoenix.PubSub.unsubscribe(Rail.PubSub, "screen_comments:#{watched}:#{user_id}")
      if watched, do: Phoenix.PubSub.unsubscribe(Rail.PubSub, "finding_comments:#{watched}:#{user_id}")
      if watched, do: Phoenix.PubSub.unsubscribe(Rail.PubSub, "comment_reads:#{watched}:#{user_id}")
      Phoenix.PubSub.subscribe(Rail.PubSub, "diff_comments:#{task_id}")
      Phoenix.PubSub.subscribe(Rail.PubSub, "diff_comments:#{task_id}:#{user_id}")
      Phoenix.PubSub.subscribe(Rail.PubSub, "plan_comments:#{task_id}:#{user_id}")
      Phoenix.PubSub.subscribe(Rail.PubSub, "screen_comments:#{task_id}:#{user_id}")
      Phoenix.PubSub.subscribe(Rail.PubSub, "finding_comments:#{task_id}:#{user_id}")
      Phoenix.PubSub.subscribe(Rail.PubSub, "comment_reads:#{task_id}:#{user_id}")
    end

    assign(socket, :watched_comments_task_id, if(connected?(socket), do: task_id, else: watched))
  end

  defp watch_outputs(socket, %Task{id: task_id}) do
    watched = socket.assigns.watched_outputs_task_id

    if connected?(socket) and watched != task_id do
      if watched, do: Phoenix.PubSub.unsubscribe(Rail.PubSub, "outputs:#{watched}")
      Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")
    end

    assign(socket, :watched_outputs_task_id, if(connected?(socket), do: task_id, else: watched))
  end

  defp push_frame(socket, data) do
    Process.send_after(self(), :frame_window_closed, @frame_interval_ms)

    socket
    |> assign(:frame_window_open?, true)
    |> push_event("browser:frame", %{data: data})
  end

  defp discardable?(%Task{cleaned_up_at: nil, merged_at: nil, parent_task_id: nil, stage: stage}),
    do: stage not in [:merged, :split]

  defp discardable?(%Task{}), do: false

  defp act(:discard, scope, task), do: Pipeline.discard_task(scope, task)
  defp act(:plan, scope, task), do: Pipeline.return_to_plan(scope, task)

  defp after_stops?({step, _reason}) when step in [:branch_not_deleted, :pull_request_not_closed], do: true
  defp after_stops?(:task_busy), do: true
  defp after_stops?(_reason), do: false

  defp pick(%{assigns: %{discard_choice: choice}} = socket, choice), do: socket

  defp pick(socket, choice) do
    socket
    |> assign(:discard_choice, choice)
    |> assign(:discard_error, nil)
    |> assign(:discard_stopped, false)
  end

  defp coderabbit_error(:coderabbit_pending), do: "CodeRabbit is already reviewing this pull request."
  defp coderabbit_error(:no_github_token), do: "Connect GitHub in Connected accounts to ask CodeRabbit. Nothing was sent."
  defp coderabbit_error(:no_pull_request), do: "This task has no pull request yet."
  defp coderabbit_error(:no_checkout), do: "This task's checkout is gone, so there is no commit to review."
  defp coderabbit_error(:cleaned_up), do: "This task is cleaned up."
  defp coderabbit_error(:merged), do: "This task is already merged."
  defp coderabbit_error(:merging), do: "A merge is under way."
  defp coderabbit_error(:not_found), do: "This task is not in a project you can open."
  defp coderabbit_error({:invalid_stage, stage}), do: "This task is at #{Task.stage_label(stage)}."
  defp coderabbit_error({:github_api_error, _status, %{"message" => said}}), do: "GitHub refused the comment: #{said}"
  # coveralls-ignore-start (a refusal nobody has written a sentence for yet)
  defp coderabbit_error(reason), do: "That did not go through: #{inspect(reason)}"
  # coveralls-ignore-stop

  defp discard_error(:plan, :not_discardable, _stopped),
    do: "This task already went back to Plan, or was discarded or cleaned up."

  defp discard_error(:discard, :not_discardable, _stopped), do: "This task was already discarded or cleaned up."

  defp discard_error(choice, {:branch_not_deleted, "" <> reason}, stopped),
    do: "GitHub refused to delete the branch: #{reason}. " <> left_as_was(choice, stopped)

  defp discard_error(choice, {:branch_not_deleted, _reason}, stopped),
    do: "GitHub refused to delete the branch. " <> left_as_was(choice, stopped)

  defp discard_error(choice, {:pull_request_not_closed, _reason}, stopped),
    do: "GitHub refused to close the pull request. " <> left_as_was(choice, stopped)

  defp discard_error(choice, :task_busy, _stopped), do: "A run was still finishing. #{again(choice)} to stop it."

  defp discard_error(:plan, :merging, _stopped),
    do: "A merge is in progress. Take it back to Plan once it finishes or fails."

  defp discard_error(:discard, :merging, _stopped), do: "A merge is in progress. Discard once it finishes or fails."
  defp discard_error(:plan, _reason, _stopped), do: "Could not take the task back to Plan."
  defp discard_error(:discard, _reason, _stopped), do: "Could not discard the task."

  defp left_as_was(choice, true),
    do: "The runs are stopped; the checkout and ticket are as they were. #{again(choice)} to finish."

  defp left_as_was(choice, false), do: "The checkout and ticket are as they were. #{again(choice)} to finish."

  defp again(:plan), do: "Click Back to Plan again"
  defp again(:discard), do: "Discard again"

  defp claim_error(:already_assigned), do: "Somebody else claimed this issue first"
  defp claim_error(:github_not_linked), do: "Connect GitHub in Connected accounts before claiming an issue"
end
