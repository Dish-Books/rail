defmodule RailWeb.Live.RunConversation do
  @moduledoc """
  One task's conversation with its agents, and the composer that talks to them.

  Which run is being read is the page's tab; what is typed into the box and
  whether the raw log is showing mean nothing outside this view, so they live
  here. What the page also owns is the subscription: a LiveComponent cannot
  subscribe, so new log lines arrive through `send_update/3`.
  """
  use RailWeb, :live_component

  import Rail.Pipeline.Utils.DrivingLine
  import RailWeb.Utils.RefuseImages

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Turn
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users
  alias RailWeb.Live.QuestionCard

  @doc """
  Takes the task and its runs; everything else the conversation decides itself.

  `stage_run` is the run the page's tab picked out, and it is what is read here;
  a tab whose role has not run passes `nil`. Rendered without the key at all, the
  most recent run is read.

  `questions` are every question the run asked, which a sent round's message reads back from, and
  `round_questions` its unsent round with the past answers matched to it in `suggestions`.

  `appended_events` may arrive on their own from the page's `run:<id>`
  subscriptions, tagged with the run they belong to, in which case only the log
  of that run is extended, and only if it is the one being read.
  """
  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:image_error, nil)
      |> allow_upload(:images,
        accept: [".png", ".jpg", ".jpeg", ".gif", ".webp"],
        max_entries: 10,
        max_file_size: 10_000_000
      )

    {:ok, socket}
  end

  # A send reloads the log from the database, and the broadcast for the lines it
  # just wrote can land after that, so lines already held are dropped.
  @impl true
  def update(%{appended_events: events, run_id: run_id}, socket) do
    case socket.assigns.selected_run do
      %Run{id: ^run_id} ->
        held = MapSet.new(socket.assigns.run_events, & &1.id)
        fresh = Enum.reject(events, &MapSet.member?(held, &1.id))
        {:ok, assign_run_events(socket, socket.assigns.run_events ++ fresh)}

      _other_run ->
        {:ok, socket}
    end
  end

  # Another of the reader's tabs saved, removed or sent plan comments.
  def update(%{reload_plan_comments: true}, socket) do
    {:ok, assign_plan_comments(socket)}
  end

  # Another of the reader's tabs saved, removed or sent finding, diff or screen comments, which the Review tray lists.
  def update(%{reload_review_comments: true}, socket) do
    {:ok, assign_review_comments(socket)}
  end

  # What Send sends of the findings and whether it can, which the Review stage works out and the page hands on. A
  # refused Send's reason is stale once the gate is read again, which says what holds Send now.
  def update(%{review_tray: tray}, socket) do
    socket = socket |> assign_defaults() |> assign(:review_tray, tray) |> assign(:tray_error, nil)
    {:ok, socket}
  end

  def update(%{lifted_plan_comments: ids}, socket) do
    socket = socket |> assign_defaults() |> assign(:lifted_comments, ids)
    {:ok, socket}
  end

  def update(assigns, socket) do
    socket = socket |> assign_defaults() |> assign_new(:compact, fn -> false end)
    runs = sort_runs(assigns.runs)
    selected_run = pick_run(runs, Map.fetch(assigns, :stage_run))

    socket =
      socket
      |> assign(assigns)
      |> assign(:runs, runs)
      |> assign(:selected_run, selected_run)
      |> assign(:round_questions, round_of(Map.get(assigns, :round_questions, []), selected_run))
      |> assign_line(selected_run)
      |> assign_run_events(load_run_events(selected_run))
      |> assign_plan_comments()
      |> assign_review_comments()

    {:ok, socket}
  end

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:has_runs, assigns.selected_run != nil)
      |> assign(
        :show_review_tray,
        assigns.review_pane and not assigns.show_raw_log and review_run?(assigns) and assigns.review_tray != nil
      )

    ~H"""
    <div
      id={if @compact, do: "conversation-tray", else: "conversation-tab-root"}
      data-qa={if @compact, do: "conversation_tray", else: "conversation-tab"}
      class={if @compact, do: "shrink-0", else: "flex flex-col flex-1 min-h-0"}
    >
      <%= if @compact do %>
        <.plan_comment_tray
          :if={@has_runs and not @closed}
          comments={@plan_comments}
          missing={@missing_anchors}
          changed={@lifted_comments}
          open={@tray_open}
          can_send={Run.can_chat?(@selected_run)}
          plan_running={Run.running?(@selected_run)}
          agent={tray_agent(assigns)}
          target={@myself}
        />

        <.review_comment_tray
          :if={@show_review_tray}
          fix={@review_tray.fix}
          new_issues={@review_tray.new_issues}
          finding_comments={@review_finding_comments}
          diff_comments={@review_diff_comments}
          screen_comments={@review_screen_comments}
          rulings={@review_tray.rulings}
          gate={@review_tray.gate}
          open={@tray_open}
          error={@tray_error}
          target={@myself}
        />
      <% else %>
        <%= if not @has_runs do %>
          <!-- 4.1 Empty State: the role on the tab has not run this task -->
          <div
            id="conversation-empty-state"
            data-qa="conversation_empty_state"
            class="flex flex-1 items-center justify-center min-h-[300px] text-center p-8"
          >
            <p class="text-sm font-medium text-slate-500 dark:text-slate-400">
              This role has not run on the task yet.
            </p>
          </div>
        <% else %>
          <div class="flex flex-col flex-1 min-h-0">
            <!-- 4.3 Role Row: who is being read, and for how long -->
            <div
              id="role-selector-row"
              data-qa="role-selector-row"
              class="flex items-center gap-x-3 gap-y-2 px-5 py-4 border-b border-slate-200 dark:border-slate-700"
            >
              <% role = selected_role(@selected_run, @roles_map) %>
              <% state = Run.state(@selected_run) %>
              <% usage? = @selected_run.status == :waiting_for_usage %>
              <span
                data-qa="conversation-state-dot"
                data-state={if usage?, do: :waiting_for_usage, else: state}
                class={[
                  "h-2 w-2 rounded-full shrink-0",
                  state == :running && "bg-green-500",
                  (state == :waiting and not usage?) && "ring-2 ring-inset ring-violet-400",
                  usage? && "border-2 border-dashed border-violet-400",
                  state not in [:running, :waiting] && "bg-slate-400 dark:bg-slate-500"
                ]}
              />
              <span
                id={"conversation-role-#{role.id}"}
                data-qa="conversation-role"
                class="shrink-0 max-w-[40%] text-sm font-semibold text-slate-900 dark:text-slate-100 truncate"
              >
                {role.name}
              </span>
              <span
                :if={role.model}
                id="conversation-model"
                data-qa="conversation-model"
                class="min-w-0 shrink-[4] font-mono text-[11px] text-slate-500 dark:text-slate-400 truncate"
              >
                {role.model}
              </span>

              <.account_chip account={@account} model={role.model} />

              <!-- Every turn the agent has taken on this run, added up: the run's own
            started_at is reset by each one and says nothing about the rest. -->
              <span
                id={"elapsed-run-#{@selected_run.id}"}
                phx-hook="Elapsed"
                data-started-at={format_started_at(@running_since)}
                data-elapsed-seconds={@settled_seconds}
                data-qa="elapsed-text"
                title="Total time the agent has spent on this run"
                class="shrink-0 font-mono text-xs text-slate-500 dark:text-slate-400"
              >
                {format_duration(@elapsed_seconds)}
              </span>
            </div>

            <!-- Transcript Area: Raw Log vs ChatPane -->
            <div class="flex flex-col flex-1 min-h-0">
              <%= if @show_raw_log do %>
                <!-- 4.13 Raw Log View -->
                <.raw_log_view
                  run={@selected_run}
                  log_lines={@log_lines}
                  runs={@runs}
                  roles_map={@roles_map}
                  target={@myself}
                />
              <% else %>
                <!-- 4.7 - 4.12 ChatPane Layout & Composer -->
                <.chat_pane
                  task={@task}
                  run={@selected_run}
                  role={selected_role(@selected_run, @roles_map)}
                  turns={@turns}
                  reader_id={reader_id(@current_scope)}
                  senders={@senders}
                  expanded_activities={@expanded_activities}
                  runs={@runs}
                  roles_map={@roles_map}
                  usage_wait={@usage_wait}
                  questions={@questions}
                  target={@myself}
                />
              <% end %>
            </div>

            <!-- 4.4 Run Metadata Row -->
            <div
              id="run-metadata-row"
              data-qa="run-metadata-row"
              class="flex items-center flex-wrap gap-x-1.5 gap-y-1 px-5 py-3 font-mono text-xs text-slate-500 dark:text-slate-400"
            >
              <span id="metadata-run-status">
                {format_run_status(@selected_run.status)} ·
              </span>

              <span :if={Run.usage(@selected_run)} id="metadata-run-usage">
                {Run.usage(@selected_run)} ·
              </span>

              <span
                :if={@selected_run.conversation_id not in [nil, ""]}
                id="metadata-run-conversation-id"
                title={@selected_run.conversation_id}
                class="select-text truncate max-w-[10rem]"
              >
                {"conversation #{@selected_run.conversation_id}"} ·
              </span>

              <button
                type="button"
                id="toggle-raw-log"
                data-qa="toggle-raw-log"
                phx-click="toggle_raw_log"
                phx-target={@myself}
                class="font-semibold text-blue-600 dark:text-blue-400 hover:underline cursor-pointer"
              >
                {if @show_raw_log, do: "Show chat", else: "Raw log"}
              </button>
            </div>

            <p
              :if={@closed and not @show_raw_log and @round_questions == []}
              id="conversation-closed"
              data-qa="conversation_closed"
              class="shrink-0 px-5 py-4 border-t border-slate-200 dark:border-slate-700 text-[13px] text-slate-500 dark:text-slate-400"
            >
              {@closed_reason}
            </p>

            <.plan_comment_tray
              :if={not @show_raw_log and not @closed}
              comments={@plan_comments}
              missing={@missing_anchors}
              changed={@lifted_comments}
              open={@tray_open}
              can_send={Run.can_chat?(@selected_run)}
              plan_running={Run.running?(@selected_run)}
              agent={tray_agent(assigns)}
              target={@myself}
            />

            <.review_comment_tray
              :if={@show_review_tray}
              fix={@review_tray.fix}
              new_issues={@review_tray.new_issues}
              finding_comments={@review_finding_comments}
              diff_comments={@review_diff_comments}
              screen_comments={@review_screen_comments}
              rulings={@review_tray.rulings}
              gate={@review_tray.gate}
              open={@tray_open}
              error={@tray_error}
              target={@myself}
            />

            <!-- An open round takes the composer's place until it is sent or dismissed, and hides with it, keeping what was typed. -->
            <.live_component
              :if={@round_questions != []}
              module={QuestionCard}
              id={"question-card-#{@selected_run.id}"}
              questions={@round_questions}
              suggestions={@suggestions}
              run={@selected_run}
              current_scope={@current_scope}
              hidden={@show_raw_log}
            />

            <.composer
              :if={not @show_raw_log and not @closed and @round_questions == []}
              task={@task}
              run={@selected_run}
              role={selected_role(@selected_run, @roles_map)}
              chat_input={@chat_input}
              chat_sending={@chat_sending}
              upload={@uploads.images}
              held_images={@held_images}
              image_error={@image_error}
              can_retry={retryable?(@selected_run, @task, @roles_map)}
              line={@line}
              usage_wait={@usage_wait}
              target={@myself}
            />
          </div>
        <% end %>
      <% end %>
    </div>
    """
  end

  # --- ChatPane Component ---

  attr :task, :any, required: true
  attr :run, :any, required: true
  attr :role, :any, required: true
  attr :turns, :list, default: []
  attr :reader_id, :string, default: nil
  attr :senders, :map, default: %{}, doc: "each sender's name by id, `nil` for one who is gone"
  attr :expanded_activities, MapSet, required: true
  attr :runs, :list, default: []
  attr :roles_map, :map, default: %{}
  attr :usage_wait, :map, default: nil
  attr :questions, :list, default: [], doc: "every question the run asked, which a sent round reads back from"
  attr :target, :any, required: true

  def chat_pane(assigns) do
    assigns =
      assigns
      |> assign(:messages, assigns.turns)
      |> assign(:has_messages, assigns.turns != [])
      |> assign(:identifier, identifier(assigns.task))

    ~H"""
    <div id="chat-pane-root" data-qa="chat-pane" class="flex flex-col flex-1 min-h-0">
      <!-- Messages List / Empty State with Autoscroll Hook -->
      <div
        id="chat-messages"
        data-qa="chat-messages"
        data-run-id={@run.id}
        phx-hook="ChatAutoscroll"
        class="flex-1 overflow-y-auto overflow-x-hidden px-5 py-5 space-y-4"
      >
        <%= if not @has_messages do %>
          <!-- Empty State -->
          <div
            id="chat-empty-state"
            data-qa="chat-empty-state"
            class="flex items-center justify-center h-48 text-center"
          >
            <p class="text-sm font-medium text-slate-500 dark:text-slate-400">
              No messages yet.
            </p>
          </div>
        <% else %>
          <%= for {msg, idx} <- Enum.with_index(@messages) do %>
            <.message_item
              msg={msg}
              idx={idx}
              sender={sender_label(msg, @reader_id, @senders)}
              role={@role}
              runs={@runs}
              roles_map={@roles_map}
              expanded_activities={@expanded_activities}
              worktree_path={@task.worktree_path}
              task_id={@task.id}
              identifier={@identifier}
              usage_wait={@usage_wait}
              questions={@questions}
              target={@target}
            />
          <% end %>
        <% end %>
      </div>
    </div>
    """
  end

  # --- Message Item Subcomponent ---

  attr :msg, :any, required: true
  attr :idx, :any, required: true
  attr :sender, :string, default: "You"
  attr :role, :any, required: true
  attr :runs, :list, default: []
  attr :roles_map, :map, default: %{}
  attr :expanded_activities, MapSet, required: true
  attr :worktree_path, :string, required: true
  attr :task_id, :string, default: nil, doc: "the task whose attachments a message's pictures are"
  attr :identifier, :string, default: nil, doc: "the issue's identifier, which a round's ticket section shows"
  attr :usage_wait, :map, default: nil
  attr :questions, :list, default: []
  attr :target, :any, required: true

  def message_item(assigns) do
    msg = assigns.msg
    usage_waiting? = match?(%OsProcess{status: :waiting_for_usage}, msg.process)
    process_id = msg.process && msg.process.id

    assigns =
      assigns
      |> assign(:author, msg.author)
      |> assign(:text, msg.content || "")
      |> assign(:waiting?, match?(%OsProcess{status: :waiting_for_resources}, msg.process))
      |> assign(:usage_waiting?, usage_waiting?)
      |> assign(:account, if(not usage_waiting?, do: turn_account(msg.process)))
      |> assign(:show_usage_card, usage_waiting? and match?(%{os_process: %{id: ^process_id}}, assigns.usage_wait))
      |> assign(:round, msg.author == :human && PlanComment.parse_message(msg.content || ""))
      |> assign(:review_send, msg.author == :human && FixPlan.parse_note(msg.content || ""))
      |> assign(:answers, answers(msg, assigns.questions))

    ~H"""
    <%= case @author do %>
      <% :turn_start -> %>
        <!-- The boundary between one spawn of the agent and the next: when it
        started and what it cost. The log lines carry no time of their own. -->
        <div
          id={"msg-#{@idx}"}
          data-qa="turn-start"
          class="flex items-center gap-3 pt-2 first:pt-0 text-[11px] text-slate-400 dark:text-slate-500"
        >
          <span class="h-px flex-1 bg-slate-200 dark:bg-slate-700" />
          <span class="font-mono min-w-0 flex items-center gap-1.5" data-qa="turn-start-label">
            <span class="shrink-0">{@text}</span>
            <span :if={@account}>·</span>
            <span :if={@account} class="truncate" data-qa="turn-account">{Backend.display_name(
              @account
            )}</span>
            <%!-- The hook owns this element's whole text, so the separator sits outside it. --%>
            <span :if={@msg.at}>·</span>
            <span :if={@waiting?} class="text-violet-500 dark:text-violet-400">
              waiting for resources since
            </span>
            <span :if={@usage_waiting?} class="shrink-0 text-violet-500 dark:text-violet-400">
              waiting for usage since
            </span>
            <span
              :if={@msg.at}
              id={"turn-time-#{@idx}"}
              phx-hook="LocalTime"
              data-at={DateTime.to_iso8601(@msg.at)}
              data-qa="turn-time"
              class={[
                "shrink-0",
                (@waiting? or @usage_waiting?) && "text-violet-500 dark:text-violet-400"
              ]}
            >
              {Calendar.strftime(@msg.at, "%H:%M")}
            </span>
            <span :if={@msg.duration_seconds}>·</span>
            <span :if={@msg.duration_seconds} data-qa="turn-duration">
              {format_duration(@msg.duration_seconds)}
            </span>
          </span>
          <span class="h-px flex-1 bg-slate-200 dark:bg-slate-700" />
        </div>
        <.usage_card :if={@show_usage_card} wait={@usage_wait} target={@target} />
      <% :human -> %>
        <%!-- A round of plan comments reads back into the card it was sent from. --%>
        <.plan_comment_card
          :if={@round}
          id={"msg-#{@idx}"}
          sender={@sender}
          round={@round}
          identifier={@identifier}
          task_id={@task_id}
        />
        <%!-- A Send from the Review tray reads back into what it sent. --%>
        <.review_send_card
          :if={@review_send}
          id={"msg-#{@idx}"}
          sender={@sender}
          sent={@review_send}
          task_id={@task_id}
        />
        <%!-- A sent round of answers reads back into each question beside its answer. --%>
        <.answers_card
          :if={@answers}
          id={"msg-#{@idx}"}
          sender={@sender}
          from={:person}
          items={@answers}
          task_id={@task_id}
        />
        <!-- 4.8 _HumanBubble (right-aligned, plain selectable text, NOT markdown) -->
        <div
          :if={!@round and !@review_send and !@answers}
          id={"msg-#{@idx}"}
          data-qa="human-bubble"
          class="w-fit max-w-[85%] ml-auto mt-3.5 px-3 py-2 rounded-xl rounded-br-xs bg-slate-100 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 text-slate-800 dark:text-slate-100 space-y-1"
        >
          <div class="flex items-center gap-1 text-[11px] font-semibold text-slate-500 dark:text-slate-400">
            <.icon name="pi-user" class="h-3 w-3 shrink-0" />
            <span data-qa="human-bubble-sender">{@sender}</span>
          </div>
          <%!-- Kept on one line: pre-wrap would render the template's own indentation. --%>
          <div
            :if={String.trim(@text) != ""}
            phx-no-format
            class="text-[13px] whitespace-pre-wrap wrap-break-word select-text leading-relaxed"
          >{String.trim(@text)}</div>
          <%!-- Below the words, as a send writes them, so pictures sent after them read after them. --%>
          <div
            :if={@msg.images != [] and @task_id}
            data-qa="human-bubble-images"
            class="flex flex-wrap gap-2 pt-1"
          >
            <a
              :for={file <- @msg.images}
              href={~p"/tasks/#{@task_id}/attachments/#{file}"}
              target="_blank"
              rel="noopener"
              class="block rounded-lg overflow-hidden border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 focus-visible:outline-2 focus-visible:outline-blue-500"
            >
              <img
                src={~p"/tasks/#{@task_id}/attachments/#{file}"}
                alt="Attached picture"
                class="h-32 w-auto max-w-60 object-cover"
              />
            </a>
          </div>
        </div>
      <% :reminder -> %>
        <.answers_card :if={@answers} id={"msg-#{@idx}"} sender="Rail" from={:rail} items={@answers} />
        <!-- What Rail sent the agent on its own: the human bubble's shape, because
        it is a message to the agent, but saying it was Rail and which reminder. -->
        <div
          :if={!@answers}
          id={"msg-#{@idx}"}
          data-qa="reminder-bubble"
          class="w-fit max-w-[85%] ml-auto mt-3.5 px-3 py-2 rounded-xl rounded-br-xs bg-slate-100 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 text-slate-800 dark:text-slate-100 space-y-1"
        >
          <div class="flex items-center gap-1 text-[11px] font-semibold text-slate-500 dark:text-slate-400">
            <.icon name="pi-robot" class="h-3 w-3 shrink-0" />
            <span>Rail, automatically</span>
            <span class="font-normal">· {@msg.label}</span>
          </div>
          <%!-- Kept on one line: pre-wrap would render the template's own indentation. --%>
          <div
            phx-no-format
            class="text-[13px] whitespace-pre-wrap wrap-break-word select-text leading-relaxed"
          >{String.trim(@text)}</div>
        </div>
      <% :role -> %>
        <!-- 4.8 _RoleBubble (unframed markdown: the sidebar already says who is talking) -->
        <div
          id={"msg-#{@idx}"}
          data-qa="role-bubble"
          class="text-slate-900 dark:text-slate-100"
        >
          <div class="select-text prose dark:prose-invert max-w-none text-[13px] leading-relaxed">
            <.markdown
              content={@text}
              class="wrap-break-word prose-table:block prose-table:overflow-x-auto"
            />
          </div>
        </div>
      <% :activity -> %>
        <!-- 4.8 _ActivityTile (collapsible tool activity) -->
        <% expanded = MapSet.member?(@expanded_activities, to_string(@idx)) %>
        <% steps = tool_steps(@text, @worktree_path) %>
        <% error_count = Enum.count(steps, & &1.error?) %>
        <%!-- A refused call is one call: its error line is flagged, not counted again. --%>
        <% calls = Enum.reject(steps, & &1.error?) %>
        <div
          id={"activity-tile-#{@idx}"}
          data-qa="activity-tile"
          class="max-w-[720px] rounded-lg border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 overflow-hidden"
        >
          <button
            type="button"
            phx-click="toggle_activity"
            phx-target={@target}
            phx-value-index={@idx}
            class="w-full flex items-center gap-2 px-3 py-2 text-xs text-slate-500 dark:text-slate-400 hover:bg-slate-50 dark:hover:bg-slate-800 transition-colors cursor-pointer text-left"
          >
            <.icon name="pi-wrench" class="h-3.5 w-3.5 shrink-0" />
            <span class="font-medium text-slate-700 dark:text-slate-300 shrink-0">
              {if length(calls) == 1,
                do: "Tool activity (1 step)",
                else: "Tool activity (#{length(calls)} steps)"}
            </span>
            <span class="truncate">{tool_names_summary(calls)}</span>
            <span
              :if={error_count > 0}
              class="inline-flex items-center gap-1 shrink-0 text-red-600 dark:text-red-400"
            >
              <.icon name="pi-warning-circle" class="h-3.5 w-3.5" />
              {error_count}
            </span>
            <.icon
              name={if expanded, do: "pi-caret-up", else: "pi-caret-down"}
              class="h-4 w-4 shrink-0 ml-auto"
            />
          </button>

          <ul
            :if={expanded}
            id={"activity-content-#{@idx}"}
            data-qa="activity-content"
            class="border-t border-slate-200 dark:border-slate-700 divide-y divide-slate-100 dark:divide-slate-800 select-text"
          >
            <li
              :for={step <- steps}
              data-qa="activity-step"
              class={[
                "flex items-start gap-2 px-3 py-1.5 text-xs",
                step.error? &&
                  "border-l-2 border-l-red-500 text-red-700 dark:text-red-300"
              ]}
            >
              <%= if step.error? do %>
                <.icon name="pi-warning-circle" class="h-3.5 w-3.5 shrink-0 mt-px" />
                <div class="min-w-0 flex-1 space-y-0.5">
                  <div :if={step.name} class="font-medium">{step.name}</div>
                  <%!-- Kept on one line: pre-wrap would render the template's own indentation. --%>
                  <p
                    phx-no-format
                    title={step.detail}
                    class="font-mono text-[11px] whitespace-pre-wrap wrap-break-word line-clamp-6 text-red-600/90 dark:text-red-300/90"
                  >{String.trim(step.detail)}</p>
                </div>
              <% else %>
                <.icon
                  name={tool_icon(step.name)}
                  class="h-3.5 w-3.5 shrink-0 mt-px text-slate-400 dark:text-slate-500"
                />
                <span :if={step.name} class="font-medium shrink-0 text-slate-900 dark:text-slate-100">
                  {step.name}
                </span>
                <span
                  title={step.detail}
                  class="font-mono min-w-0 truncate text-slate-500 dark:text-slate-400"
                >
                  {step.detail}
                </span>
              <% end %>
            </li>
          </ul>
        </div>
      <% :driving -> %>
        <!-- One thing Rail did to the page, on its own: the instruction it was
        given, or one step it took carrying it out. Separate blocks because they
        are separate events, and a step that was refused or repeated should be as
        countable as one that landed.

        The word for what happened is lifted out of the line and set beside it, so
        a column of these reads as a sequence of actions rather than as forty
        sentences that happen to start differently. -->
        <div
          id={"msg-#{@idx}"}
          data-qa="driving-step"
          data-step={driving_kind(@text)}
          class={[
            "my-1.5 flex items-baseline gap-2.5 rounded-md border px-3 py-2 font-mono text-[11px] select-text",
            driving_kind(@text) == "step" &&
              "relative ml-5 border-slate-200/70 dark:border-slate-700/60 " <>
                "before:absolute before:-left-5 before:-top-1.5 before:-bottom-1.5 before:w-px " <>
                "before:bg-slate-200 dark:before:bg-slate-700 " <>
                "after:absolute after:-left-5 after:top-1/2 after:w-5 after:h-px " <>
                "after:bg-slate-200 dark:after:bg-slate-700",
            driving_kind(@text) == "instruction" &&
              "border-slate-200 dark:border-slate-700 bg-slate-50 dark:bg-slate-800/40"
          ]}
        >
          <span
            data-qa="driving-verb"
            class={[
              "shrink-0 rounded px-1.5 py-0.5 text-[10px] font-bold uppercase tracking-wider",
              driving_tone(@text)
            ]}
          >
            {driving_verb(@text)}
          </span>

          <%!-- The line's own wrapping, without the template's indentation. --%><span
            phx-no-format
            class="min-w-0 flex-1 whitespace-pre-wrap wrap-break-word text-slate-600 dark:text-slate-300"
          >{driving_rest(@text)}</span>
        </div>
      <% :subagent -> %>
        <.subagent_block
          msg={@msg}
          idx={@idx}
          roles_map={@roles_map}
          role={@role}
          runs={@runs}
          sender={@sender}
          expanded_activities={@expanded_activities}
          worktree_path={@worktree_path}
          target={@target}
        />
      <% :command -> %>
        <.command_block
          msg={@msg}
          idx={@idx}
          expanded_activities={@expanded_activities}
          target={@target}
        />
      <% :event -> %>
        <!-- 4.8 _EventTile -->
        <%= cond do %>
          <% String.starts_with?(@text, "[error]") -> %>
            <div
              id={"msg-#{@idx}"}
              data-qa="error-event"
              class="flex items-start gap-2 px-3 py-2 rounded-md bg-red-500/10 border border-red-500/30 text-red-700 dark:text-red-300 text-xs my-1"
            >
              <.icon name="pi-warning-circle" class="h-4 w-4 shrink-0 mt-px" />
              <%!-- Kept on one line: pre-wrap would render the template's own indentation. --%>
              <span
                phx-no-format
                class="min-w-0 select-text font-mono whitespace-pre-wrap wrap-break-word"
              >{String.replace_prefix(@text, "[error] ", "")}</span>
            </div>
          <% String.starts_with?(@text, "[rail]") -> %>
            <div
              id={"msg-#{@idx}"}
              data-qa="rail-event"
              class="flex items-center gap-2 px-2.5 py-1.5 rounded-md bg-blue-500/10 border border-blue-500/30 text-blue-700 dark:text-blue-300 font-mono text-[11px] mt-4 mb-1"
            >
              <.icon name="pi-info" class="h-3.5 w-3.5 shrink-0" />
              <span class="min-w-0 select-text wrap-break-word">{@text}</span>
            </div>
          <% true -> %>
            <div
              id={"msg-#{@idx}"}
              data-qa="system-event"
              class="text-center font-mono text-[11px] text-slate-500 dark:text-slate-400 select-text wrap-break-word my-0.5"
            >
              {@text}
            </div>
        <% end %>
    <% end %>
    """
  end

  # --- Subagent Block Subcomponent ---

  attr :msg, Turn, required: true
  attr :idx, :any, required: true
  attr :roles_map, :map, required: true
  attr :role, :any, required: true
  attr :runs, :list, required: true
  attr :sender, :string, required: true
  attr :expanded_activities, MapSet, required: true
  attr :worktree_path, :string, required: true
  attr :target, :any, required: true

  # A line naming who a lead handed work to, the work it was given and what their saves came to, opening
  # onto their own transcript: open while they work, closed after, and a click flips that either way.
  def subagent_block(assigns) do
    %Turn{status: status, turns: turns, label: label, content: content} = assigns.msg
    key = "sub-#{assigns.idx}"
    saved = subagent_saved(assigns.msg)
    {name, work} = subagent_name(label, content) || {plan_subagent_name(label), content}

    assigns =
      assigns
      |> assign(:key, key)
      |> assign(:name, name)
      |> assign(:work, work)
      |> assign(:saved, saved)
      |> assign(:open?, turns != [] and status == :running != MapSet.member?(assigns.expanded_activities, key))

    ~H"""
    <div
      id={"subagent-#{@idx}"}
      data-qa="subagent-block"
      data-status={@msg.status}
      class="rounded-lg border border-slate-200 dark:border-slate-700 bg-slate-50 dark:bg-slate-800/40 overflow-hidden"
    >
      <button
        type="button"
        phx-click="toggle_activity"
        phx-target={@target}
        phx-value-index={@key}
        disabled={@msg.turns == []}
        aria-expanded={to_string(@open?)}
        class="w-full flex items-center gap-2.5 px-3 py-2 text-xs text-left cursor-pointer disabled:cursor-default hover:bg-slate-100 dark:hover:bg-slate-800/70"
      >
        <span :if={@msg.status == :running} class="relative flex size-2 mx-[3.5px] shrink-0">
          <span class="absolute inline-flex size-full rounded-full bg-blue-400 opacity-75 motion-safe:animate-ping" />
          <span class="relative inline-flex size-2 rounded-full bg-blue-500" />
        </span>
        <.icon
          :if={@msg.status == :done}
          name="pi-check-circle"
          class="size-[15px] text-emerald-500 dark:text-emerald-400"
        />
        <.icon
          :if={@msg.status == :failed}
          name="pi-warning-circle"
          class="size-[15px] text-red-500 dark:text-red-400"
        />
        <.icon
          :if={@msg.status == :skipped}
          name="pi-minus-circle"
          class="size-[15px] text-slate-400 dark:text-slate-500"
        />
        <span
          data-qa="subagent-name"
          class="font-semibold text-slate-900 dark:text-slate-100 shrink-0"
        >{@name}</span>
        <span
          data-qa="subagent-description"
          class="text-slate-500 dark:text-slate-400 truncate min-w-0"
        >
          {@work}
        </span>
        <span
          data-qa="subagent-saved"
          class={[
            "ml-auto shrink-0 font-mono text-[11px]",
            @msg.status == :failed && "text-red-600 dark:text-red-300",
            @msg.status != :failed && "text-slate-500 dark:text-slate-400"
          ]}
        >
          {@saved}
        </span>
        <.icon
          :if={@msg.turns != []}
          name={if @open?, do: "pi-caret-down", else: "pi-caret-right"}
          class="size-[13px] text-slate-400"
        />
      </button>

      <div
        :if={@open?}
        id={"subagent-transcript-#{@idx}"}
        data-qa="subagent-transcript"
        class="border-t border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 px-3 py-3 space-y-3"
      >
        <.message_item
          :for={{msg, n} <- Enum.with_index(@msg.turns)}
          msg={msg}
          idx={"#{@idx}-#{n}"}
          sender={@sender}
          role={@role}
          runs={@runs}
          roles_map={@roles_map}
          expanded_activities={@expanded_activities}
          worktree_path={@worktree_path}
          target={@target}
        />
      </div>
    </div>
    """
  end

  # --- Command Block Subcomponent ---

  attr :msg, Turn, required: true
  attr :idx, :any, required: true
  attr :expanded_activities, MapSet, required: true
  attr :target, :any, required: true

  # Open by default while it runs or once it has failed, which is when its output
  # is what someone came to read; a click flips that either way.
  def command_block(assigns) do
    %Turn{process: %OsProcess{} = process} = assigns.msg
    running? = process.status in [:starting, :running]
    waiting? = process.status == :waiting_for_resources
    failed? = not running? and not waiting? and process.exit_code != 0

    assigns =
      assigns
      |> assign(:label, command_label(process))
      |> assign(:running?, running?)
      |> assign(:waiting?, waiting?)
      |> assign(:failed?, failed?)
      |> assign(
        :open?,
        (running? or waiting? or failed?) != MapSet.member?(assigns.expanded_activities, to_string(assigns.idx))
      )

    ~H"""
    <div
      id={"command-#{@idx}"}
      data-qa="command-block"
      class={[
        "max-w-[720px] mt-4 rounded-lg border bg-white dark:bg-slate-900 overflow-hidden",
        @failed? && "border-red-500/40",
        not @failed? && "border-slate-200 dark:border-slate-700"
      ]}
    >
      <button
        type="button"
        phx-click="toggle_activity"
        phx-target={@target}
        phx-value-index={@idx}
        class="w-full flex items-center gap-2 px-3 py-2 text-xs text-slate-500 dark:text-slate-400 hover:bg-slate-50 dark:hover:bg-slate-800 transition-colors cursor-pointer text-left"
      >
        <.icon name="pi-terminal-window" class="h-3.5 w-3.5 shrink-0" />
        <span class="font-medium text-slate-700 dark:text-slate-300 shrink-0">{@label}</span>
        <span class="font-mono truncate">{@msg.process.command}</span>
        <%!-- A command still running counts up in the browser, as the header does. --%>
        <span
          id={"command-elapsed-#{@msg.process.id}"}
          phx-hook="Elapsed"
          data-started-at={if @running?, do: DateTime.to_iso8601(@msg.process.started_at)}
          data-elapsed-seconds={if @running?, do: 0, else: @msg.duration_seconds}
          data-qa="command-elapsed"
          class="font-mono shrink-0"
        >
          {format_duration(@msg.duration_seconds || 0)}
        </span>
        <span
          data-qa="command-status"
          class={[
            "ml-auto shrink-0 rounded px-1.5 py-0.5 text-[10px] font-bold uppercase tracking-wider",
            @running? && "bg-blue-500/10 text-blue-700 dark:text-blue-300",
            @waiting? && "bg-violet-500/10 text-violet-700 dark:text-violet-300",
            @failed? && "bg-red-500/10 text-red-700 dark:text-red-300",
            (not @running? and not @waiting? and not @failed?) &&
              "bg-green-500/10 text-green-700 dark:text-green-300"
          ]}
        >
          {command_status(@msg.process, @running?)}
        </span>
        <.icon name={if @open?, do: "pi-caret-up", else: "pi-caret-down"} class="h-4 w-4 shrink-0" />
      </button>
      <%!-- Kept on one line: pre-wrap would render the template's own indentation. --%>
      <pre
        :if={@open?}
        id={"command-output-#{@idx}"}
        data-qa="command-output"
        phx-hook="CommandOutput"
        phx-no-format
        class="border-t border-slate-200 dark:border-slate-700 px-3 py-2 max-h-96 overflow-auto font-mono text-[11px] leading-relaxed text-slate-700 dark:text-slate-300 whitespace-pre-wrap wrap-break-word select-text"
      >{@msg.content}</pre>
    </div>
    """
  end

  # --- Composer Component ---

  attr :task, :any, required: true
  attr :run, :any, required: true
  attr :role, :any, required: true
  attr :chat_input, :string, default: ""
  attr :chat_sending, :boolean, default: false
  attr :upload, :any, required: true, doc: "the pictures going with the message"
  attr :held_images, :list, default: [], doc: "pictures a stopped message handed back, already kept, going again"
  attr :image_error, :string, default: nil, doc: "why a picture was not added"
  attr :can_retry, :boolean, default: false
  attr :line, :map, default: nil, doc: "where a waiting run stands in the line for its sandbox"
  attr :usage_wait, :map, default: nil, doc: "what a run waiting for usage waits on"
  attr :target, :any, required: true

  def composer(assigns) do
    role = assigns.role
    run = assigns.run

    role_id = if is_map(role), do: Map.get(role, :id)
    role_name = if is_map(role), do: Map.get(role, :name, "role"), else: "role"

    is_thinking = Run.state(run) == :running
    is_queued = run != nil and is_binary(run.pending_chat) and run.pending_chat != ""
    is_unavailable = run == nil or not Run.can_chat?(run)
    sends_when = if Run.state(run) == :failed, do: "runs again", else: "is done"
    queued_text = if is_queued, do: queued_label(run.pending_chat)
    # A failed run says why beside its Retry, whether or not it has a conversation yet.
    failed = assigns.can_retry and Run.state(run) == :failed

    hint_text =
      cond do
        is_unavailable -> "Chat unavailable"
        is_queued -> "Add to queued message..."
        is_thinking -> "Message #{role_name}..."
        true -> "Message #{role_name}..."
      end

    assigns =
      assigns
      |> assign(:role_id, role_id)
      |> assign(:role_name, role_name)
      |> assign(:is_thinking, is_thinking)
      |> assign(:is_queued, is_queued)
      |> assign(:is_unavailable, is_unavailable)
      |> assign(:failed, failed)
      |> assign(:sends_when, sends_when)
      |> assign(:queued_text, queued_text)
      |> assign(:hint_text, hint_text)

    ~H"""
    <div
      id="composer-root"
      data-qa="composer chat-composer"
      class="p-4 border-t border-slate-200 dark:border-slate-700"
    >
      <!-- Thinking and queued stack: a message typed mid-turn waits behind it. -->
      <div
        :if={@is_thinking}
        id="thinking-banner"
        data-qa="thinking-banner"
        class="flex items-center justify-between gap-2 px-3 py-2 rounded-lg bg-blue-100 dark:bg-blue-900/30 border border-blue-600 dark:border-blue-500/20 mb-3"
      >
        <div class="flex items-center gap-2 text-xs font-bold text-blue-600 dark:text-blue-500">
          <svg class="animate-spin h-3.5 w-3.5" viewBox="0 0 24 24" fill="none">
            <circle class="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" stroke-width="3" />
            <path class="opacity-75" fill="currentColor" d="M4 12a8 8 0 018-8v4a4 4 0 00-4 4H4z" />
          </svg>
          <span>{"#{@role_name} is thinking..."}</span>
        </div>

        <button
          type="button"
          id="stop-run"
          data-qa="stop-run"
          phx-click="stop_run"
          phx-target={@target}
          class="inline-flex items-center gap-1 px-2.5 py-1 rounded text-xs font-semibold text-red-600 dark:text-red-500 hover:bg-red-100 dark:hover:bg-red-900/30 transition-colors cursor-pointer"
        >
          <.icon name="pi-stop-fill" class="h-3.5 w-3.5 shrink-0" />
          <span>Stop</span>
        </button>
      </div>

      <!-- In line for its sandbox: nothing is thinking yet, and it starts on its own. -->
      <div
        :if={@line}
        id="waiting-banner"
        data-qa="waiting-banner"
        class="flex items-center justify-between gap-2 px-3 py-2 rounded-lg bg-violet-100 dark:bg-violet-950/40 border border-violet-600 dark:border-violet-500/30 mb-3"
      >
        <div class="flex items-center gap-2 text-xs font-bold text-violet-700 dark:text-violet-300">
          <.icon name="pi-hourglass-medium" class="h-4 w-4 shrink-0" />
          <span>
            {@role_name} is waiting for resources · {format_ordinal(@line.position)} in line ·
            <span
              id="waiting-for"
              phx-hook="Elapsed"
              data-started-at={DateTime.to_iso8601(@line.os_process.queued_at)}
              data-elapsed-seconds="0"
            >{format_duration(DateTime.diff(DateTime.utc_now(), @line.os_process.queued_at))}</span>
          </span>
        </div>

        <button
          type="button"
          id="stop-run"
          data-qa="stop-run"
          phx-click="stop_run"
          phx-target={@target}
          class="inline-flex items-center gap-1 px-2.5 py-1 rounded text-xs font-semibold text-red-600 dark:text-red-500 hover:bg-red-100 dark:hover:bg-red-900/30 transition-colors cursor-pointer"
        >
          <.icon name="pi-stop-fill" class="h-3.5 w-3.5 shrink-0" />
          <span>Stop</span>
        </button>
      </div>

      <!-- Waiting for an account with usage left: it holds no sandbox, and starts on its own at the reset. -->
      <div
        :if={@usage_wait}
        id="usage-banner"
        data-qa="usage-banner"
        class="flex items-center justify-between gap-2 px-3 py-2 rounded-lg bg-violet-100 dark:bg-violet-950/40 border border-violet-600 dark:border-violet-500/30 mb-3"
      >
        <div class="flex items-center gap-2 text-xs font-bold text-violet-700 dark:text-violet-300 min-w-0">
          <.icon name="pi-gauge" class="h-4 w-4 shrink-0" />
          <span class="min-w-0">
            {@role_name} is waiting for usage<span :if={@usage_wait.resets_at}> · starts <.local_time
              id="usage-banner-starts-at"
              at={@usage_wait.resets_at}
            /></span>
          </span>
        </div>

        <button
          type="button"
          id="stop-run"
          data-qa="stop-run"
          phx-click="stop_run"
          phx-target={@target}
          class="inline-flex items-center gap-1 px-2.5 py-1 rounded text-xs font-semibold text-red-600 dark:text-red-500 hover:bg-red-100 dark:hover:bg-red-900/30 transition-colors cursor-pointer shrink-0"
        >
          <.icon name="pi-stop-fill" class="h-3.5 w-3.5 shrink-0" />
          <span>Stop</span>
        </button>
      </div>

      <div
        :if={@is_queued}
        id="queued-banner"
        data-qa="queued-banner"
        class="flex items-center justify-between gap-2 px-3 py-2 rounded-lg bg-slate-100 dark:bg-slate-700 border border-slate-300 dark:border-slate-600 mb-3"
      >
        <div class="flex items-center gap-2 text-xs text-slate-900 dark:text-slate-100 truncate">
          <.icon name="pi-clock" class="h-4 w-4 shrink-0 text-slate-500 dark:text-slate-400" />
          <span class="truncate">
            {"Queued: #{@queued_text} (sends when #{@role_name} #{@sends_when})"}
          </span>
        </div>

        <div class="flex items-center gap-1 shrink-0">
          <button
            :if={@is_thinking}
            type="button"
            id="send-queued-now"
            data-qa="send-queued-now"
            phx-click="stop_and_send_message"
            phx-target={@target}
            class="px-2.5 py-1 rounded text-xs font-semibold text-blue-600 dark:text-blue-500 hover:bg-blue-100 dark:hover:bg-blue-900/30 transition-colors cursor-pointer"
          >
            Send now
          </button>

          <button
            type="button"
            id="cancel-queued-message"
            data-qa="cancel-queued-message"
            phx-click="stop_run"
            phx-target={@target}
            class="px-2.5 py-1 rounded text-xs font-semibold text-slate-500 dark:text-slate-400 hover:text-slate-900 dark:hover:text-slate-100 hover:bg-slate-200 dark:hover:bg-slate-600 transition-colors cursor-pointer"
          >
            Cancel
          </button>
        </div>
      </div>

      <div
        :if={@is_unavailable and not @failed}
        id="unavailable-banner"
        data-qa="unavailable-banner"
        class="flex items-center gap-2 px-3 py-2 rounded-lg bg-slate-200 dark:bg-slate-600 text-xs text-slate-500 dark:text-slate-400 mb-3"
      >
        <.icon name="pi-info" class="h-4 w-4 shrink-0" />
        <span>{"Cannot chat with #{@role_name} yet: the role has not started a conversation."}</span>
        <button
          :if={@can_retry}
          type="button"
          id="retry-run"
          data-qa="retry-run"
          phx-click="retry_run"
          phx-target={@target}
          class="ml-auto inline-flex items-center gap-1 px-2.5 py-1 rounded text-xs font-semibold text-blue-600 dark:text-blue-400 hover:bg-blue-100 dark:hover:bg-blue-900/30 transition-colors cursor-pointer shrink-0"
        >
          <.icon name="pi-arrows-clockwise" class="h-3.5 w-3.5 shrink-0" />
          <span>Retry</span>
        </button>
      </div>

      <!-- A failed run holds what waits on it, so it says why beside its Retry, with or without a conversation. -->
      <div
        :if={@failed}
        id="failed-banner"
        data-qa="failed-banner"
        class="flex items-start gap-2 px-3 py-2 rounded-lg bg-red-50 dark:bg-red-950 border border-red-200 dark:border-red-900 text-xs text-red-700 dark:text-red-300 mb-3"
      >
        <.icon name="pi-warning-circle" class="mt-0.5 h-4 w-4 shrink-0" />
        <span class="min-w-0 flex-1 break-words">{@run.error || "#{@role_name} failed."}</span>
        <button
          type="button"
          id="retry-run"
          data-qa="retry-run"
          phx-click="retry_run"
          phx-target={@target}
          class="inline-flex items-center gap-1 px-2.5 py-1 rounded text-xs font-semibold text-blue-600 dark:text-blue-400 hover:bg-blue-100 dark:hover:bg-blue-900/30 transition-colors cursor-pointer shrink-0 focus-visible:outline-2 focus-visible:outline-blue-500"
        >
          <.icon name="pi-arrows-clockwise" class="h-3.5 w-3.5 shrink-0" />
          <span>Retry</span>
        </button>
      </div>

      <!-- Input Row: Enter sends, Shift+Enter writes a newline. Pictures pasted, dropped or attached sit in the box above the text. -->
      <form
        id="chat-composer-form"
        phx-submit="send_chat"
        phx-change="chat_input_change"
        phx-target={@target}
        class="flex items-end gap-2"
      >
        <input type="hidden" name="role_id" value={@role_id} />
        <div
          id="chat-input-box"
          phx-drop-target={@upload.ref}
          class="flex-1 min-w-0 rounded-lg border border-slate-500 dark:border-slate-400 bg-white dark:bg-slate-900 focus-within:ring-1 focus-within:ring-blue-600 dark:focus-within:ring-blue-500 has-[textarea:disabled]:opacity-50"
        >
          <div
            :if={@upload.entries != [] or @held_images != []}
            id="chat-attachments"
            data-qa="chat-attachments"
            class="flex flex-wrap gap-2 px-2 pt-2"
          >
            <.image_chip
              :for={file <- @held_images}
              id={"chat-held-#{file}"}
              name="Picture from the stopped message"
              src={~p"/tasks/#{@task.id}/attachments/#{file}"}
              phx-click="remove_held_image"
              phx-value-file={file}
              phx-target={@target}
            />
            <.image_chip
              :for={entry <- @upload.entries}
              id={"chat-attachment-#{entry.ref}"}
              name={entry.client_name}
              entry={entry}
              busy={entry.progress > 0 and not entry.done?}
              phx-click="remove_chat_image"
              phx-value-ref={entry.ref}
              phx-target={@target}
            />
          </div>
          <%!-- Kept on one line: a textarea renders the template's own indentation. --%>
          <textarea
            id="chat-input"
            name="message"
            data-qa="chat-input"
            rows="1"
            placeholder={@hint_text}
            disabled={@is_unavailable or @chat_sending}
            autocomplete="off"
            phx-hook="ChatComposer"
            data-draft-key={"rail:draft:#{@run && @run.id}"}
            data-upload-name="images"
            phx-debounce="300"
            phx-no-format
            class="block w-full resize-none border-0 px-3 py-2 text-xs sm:text-sm rounded-lg bg-transparent text-slate-900 dark:text-slate-100 placeholder-slate-500 dark:placeholder-slate-400 focus:outline-none disabled:opacity-100 disabled:cursor-not-allowed"
          >{@chat_input}</textarea>
        </div>

        <label
          id="chat-attach-image"
          data-qa="chat-attach-image"
          title="Attach pictures"
          class={[
            "inline-flex items-center justify-center h-9 w-9 rounded-lg border border-slate-300 dark:border-slate-600 text-slate-600 dark:text-slate-300 shrink-0 transition-colors focus-within:ring-1 focus-within:ring-blue-600",
            (@is_unavailable or @chat_sending) && "opacity-50 cursor-not-allowed",
            not (@is_unavailable or @chat_sending) &&
              "cursor-pointer hover:bg-slate-100 dark:hover:bg-slate-800"
          ]}
        >
          <.live_file_input
            upload={@upload}
            disabled={@is_unavailable or @chat_sending}
            class="sr-only"
          />
          <span class="sr-only">Attach pictures</span>
          <.icon name="pi-image" class="h-4 w-4 shrink-0" />
        </label>

        <button
          type="submit"
          id="chat-send-button"
          data-qa="chat-submit chat-send-button"
          disabled={@is_unavailable or @chat_sending}
          class="inline-flex items-center justify-center h-9 w-9 rounded-lg bg-blue-600 dark:bg-blue-500 text-white hover:opacity-90 disabled:opacity-50 disabled:cursor-not-allowed transition-opacity shrink-0 cursor-pointer shadow-xs"
        >
          <%= if @chat_sending do %>
            <svg class="animate-spin h-4 w-4" viewBox="0 0 24 24" fill="none">
              <circle
                class="opacity-25"
                cx="12"
                cy="12"
                r="10"
                stroke="currentColor"
                stroke-width="3"
              />
              <path class="opacity-75" fill="currentColor" d="M4 12a8 8 0 018-8v4a4 4 0 00-4 4H4z" />
            </svg>
          <% else %>
            <.icon name="pi-paper-plane-tilt" class="h-4 w-4 shrink-0" />
          <% end %>
        </button>
      </form>

      <p
        :if={@image_error}
        id="chat-image-error"
        role="alert"
        class="mt-2 flex items-start gap-2 text-xs text-red-700 dark:text-red-300"
      >
        <.icon name="pi-warning-circle" class="h-4 w-4 shrink-0 text-red-600 dark:text-red-400" />
        <span class="min-w-0 wrap-break-word">{@image_error}</span>
      </p>
    </div>
    """
  end

  # --- Raw Log View ---

  attr :run, :any, required: true
  attr :log_lines, :list, default: []
  attr :runs, :list, default: []
  attr :roles_map, :map, default: %{}
  attr :target, :any, required: true

  def raw_log_view(assigns) do
    lines = assigns.log_lines || []

    assigns =
      assigns
      |> assign(:lines, lines)
      |> assign(:has_lines, lines != [])

    ~H"""
    <div
      id="raw-log-container"
      data-qa="raw_log_container"
      data-run-id={@run.id}
      phx-hook="ChatAutoscroll"
      class="w-full flex-1 min-h-0 p-4 bg-zinc-950 text-zinc-300 font-mono text-xs overflow-y-auto overflow-x-hidden select-text"
    >
      <%= if not @has_lines do %>
        <div id="raw-log-empty-state" class="flex items-center justify-center h-48 text-zinc-500">
          <p>Nothing logged yet.</p>
        </div>
      <% else %>
        <%= for {line, idx} <- Enum.with_index(@lines) do %>
          <%!-- Kept on one line: pre-wrap would render the template's own indentation. --%>
          <div
            phx-no-format
            id={"raw-log-line-#{idx}"}
            data-qa="raw-log-line"
            class={["leading-relaxed whitespace-pre-wrap wrap-break-word", raw_log_color_class(line)]}
          >{line}</div>
        <% end %>
      <% end %>
    </div>
    """
  end

  @impl true
  def handle_event("toggle_raw_log", _params, socket) do
    {:noreply, assign(socket, :show_raw_log, not socket.assigns.show_raw_log)}
  end

  def handle_event("toggle_activity", %{"index" => index}, socket) do
    expanded = socket.assigns.expanded_activities

    expanded =
      if MapSet.member?(expanded, index), do: MapSet.delete(expanded, index), else: MapSet.put(expanded, index)

    {:noreply, assign(socket, :expanded_activities, expanded)}
  end

  # A page drawn before the plan was approved can still send these, and a closed conversation takes none.
  def handle_event(event, _params, %{assigns: %{closed: true}} = socket)
      when event in ["send_chat", "send_plan_comments", "stop_and_send_message", "retry_run"] do
    {:noreply, socket}
  end

  def handle_event("chat_input_change", params, socket) do
    socket = assign(socket, :chat_input, Map.get(params, "message") || "")

    # A picture the box cannot take comes straight back out, with why, so what is left is what sends.
    socket =
      if params["_target"] == ["images"] do
        {socket, error} = refuse_images(socket, :images)
        assign(socket, :image_error, error)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("remove_held_image", %{"file" => file}, socket) do
    {:noreply, update(socket, :held_images, &List.delete(&1, file))}
  end

  def handle_event("remove_chat_image", %{"ref" => ref}, socket) do
    socket = socket |> cancel_upload(:images, ref) |> assign(:image_error, nil)
    {:noreply, socket}
  end

  def handle_event("send_chat", params, socket) do
    message = Map.get(params, "message") || socket.assigns.chat_input

    {:noreply, send_chat(socket, socket.assigns.selected_run, message)}
  end

  # Stopping hands back whatever had not been delivered, and the composer is where
  # it belongs: still the human's to edit, re-send or throw away.
  def handle_event("stop_run", _params, socket) do
    {:ok, run, queued} = Pipeline.stop_run(socket.assigns.current_scope, socket.assigns.selected_run)
    # Its pictures come back as pictures, already kept, to go again with whatever is sent next.
    {words, files} = if queued, do: Pipeline.split_message_images(queued), else: {"", []}

    socket =
      socket
      |> assign(:chat_input, restore_draft(words, socket.assigns.chat_input))
      |> update(:held_images, &(&1 ++ files))
      |> assign(:image_error, nil)
      |> select(run)
      |> assign_plan_comments()

    {:noreply, socket}
  end

  # With no conversation there is nothing a message could resume, so the stage is
  # entered again: the run goes back to running and its role starts on the brief.
  # The curator works no stage, so entering it again would start the review agent; its Retry starts it instead.
  # Read again, so a task Discard or Back to Plan erased since this page drew starts nothing.
  def handle_event("retry_run", _params, socket) do
    %{task: %{id: task_id}, selected_run: %Run{id: run_id}, roles_map: roles_map, current_scope: scope} =
      socket.assigns

    with {:ok, task} <- Pipeline.get_task(task_id),
         %Run{} = run <- Enum.find(task.runs, &(&1.id == run_id)),
         true <- retryable?(run, task, roles_map),
         {:ok, %Run{} = run} <- retry(scope, run, task, roles_map) do
      {:noreply, select(socket, run)}
    else
      _gone_or_not_retryable -> {:noreply, socket}
    end
  end

  def handle_event("toggle_plan_comment_tray", _params, socket) do
    {:noreply, assign(socket, :tray_open, not socket.assigns.tray_open)}
  end

  # Read back rather than dropped from the list, since another tab may have sent it.
  def handle_event("remove_plan_comment", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.plan_comments, &(&1.id == id)) do
      %PlanComment{} = comment ->
        {:ok, _removed} = Pipeline.delete_plan_comment(socket.assigns.current_scope, comment)
        {:noreply, assign_plan_comments(socket)}

      nil ->
        {:noreply, socket}
    end
  end

  # Nothing left to send is a second click or another tab having sent them, and a chat that closed says why in its
  # own banner, so either way the tray is only read again.
  def handle_event("send_plan_comments", _params, socket) do
    case Pipeline.send_plan_comments(socket.assigns.current_scope, socket.assigns.selected_run) do
      {:ok, _delivery, run} ->
        send(self(), :task_changed)
        socket = socket |> select(run) |> assign_plan_comments()
        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, assign_plan_comments(socket)}
    end
  end

  def handle_event("toggle_review_tray", _params, socket) do
    {:noreply, assign(socket, :tray_open, not socket.assigns.tray_open)}
  end

  # One Send is Start fix round and Finish review both; a refusal says why in the tray's hint.
  def handle_event("send_review_tray", _params, socket) do
    case Pipeline.start_fix_round(socket.assigns.current_scope, socket.assigns.selected_run) do
      {:ok, run} ->
        send(self(), :task_changed)
        socket = socket |> assign(:tray_error, nil) |> select(run) |> assign_review_comments()
        {:noreply, socket}

      {:error, reason} ->
        socket = socket |> assign(:tray_error, tray_message(reason)) |> assign_review_comments()
        {:noreply, socket}
    end
  end

  # Read back rather than dropped from the list, since another tab may have sent it.
  def handle_event("remove_review_tray_comment", %{"kind" => kind, "id" => id}, socket) do
    %{
      current_scope: scope,
      review_finding_comments: finding,
      review_diff_comments: diff,
      review_screen_comments: screen
    } = socket.assigns

    comments =
      case kind do
        "finding" -> finding
        "diff" -> diff
        _screen -> screen
      end

    case {kind, Enum.find(comments, &(&1.id == id))} do
      {_kind, nil} -> :ok
      {"finding", comment} -> {:ok, _removed} = Pipeline.delete_finding_comment(scope, comment)
      {"diff", comment} -> {:ok, _removed} = Pipeline.delete_diff_comment(scope, comment)
      {"screen", comment} -> {:ok, _removed} = Pipeline.delete_screen_comment(scope, comment)
    end

    {:noreply, assign_review_comments(socket)}
  end

  # The finding and the state open in the Review stage, which the page tells.
  def handle_event("open_tray_finding", %{"key" => key}, socket) do
    send(self(), {:open_review_finding, key})
    {:noreply, socket}
  end

  def handle_event("open_tray_screen", %{"key" => key}, socket) do
    send(self(), {:open_review_screen, key})
    {:noreply, socket}
  end

  # The frame reports which comments' elements it could not find on the page it loaded.
  def handle_event("plan_comment_anchors", %{"missing" => missing}, socket) when is_list(missing) do
    {:noreply, assign(socket, :missing_anchors, Enum.filter(missing, &is_binary/1))}
  end

  def handle_event("plan_comment_anchors", _params, socket), do: {:noreply, socket}

  def handle_event("stop_and_send_message", _params, socket) do
    run = socket.assigns.selected_run
    _sent = Pipeline.stop_and_send_message(socket.assigns.current_scope, run)
    {:noreply, select(socket, run)}
  end

  # --- Private Helpers ---

  # Every line carries the same prefix, and forty of those down the left is a
  # column of noise: what varies is what happened.
  # Rail indents the steps it actually took under the instruction it was given,
  # so the shape of the line is already the difference between the two.
  defp driving_kind(text) do
    if String.starts_with?(driving_line(text) || "", " "), do: "step", else: "instruction"
  end

  defp driving_verb(text), do: text |> driving_split() |> elem(0)
  defp driving_rest(text), do: text |> driving_split() |> elem(1)

  # Every line starts with what happened - `do`, `goto`, `check`, `CLICK`,
  # `REFUSED` - and the rest is what it happened to.
  defp driving_split(text) do
    case (driving_line(text) || text) |> String.trim() |> String.split(" ", parts: 2) do
      [verb, rest] -> {verb, rest}
      [verb] -> {verb, ""}
    end
  end

  # A refusal is the one of these a reader should stop at. What Rail asked for
  # and what it managed to do read as themselves.
  defp driving_tone(text) do
    case driving_verb(text) do
      "REFUSED" -> "bg-amber-100 text-amber-800 dark:bg-amber-950 dark:text-amber-300"
      "check" -> "bg-emerald-100 text-emerald-800 dark:bg-emerald-950 dark:text-emerald-300"
      "plan" -> "bg-emerald-100 text-emerald-800 dark:bg-emerald-950 dark:text-emerald-300"
      verb -> if verb == String.upcase(verb), do: step_tone(), else: asked_tone()
    end
  end

  defp step_tone, do: "bg-slate-100 text-slate-600 dark:bg-slate-800 dark:text-slate-300"
  defp asked_tone, do: "bg-blue-100 text-blue-700 dark:bg-blue-950 dark:text-blue-300"

  defp send_chat(socket, %Run{} = run, message) do
    {uploaded, _in_flight} = uploaded_entries(socket, :images)

    held = socket.assigns.held_images

    if (String.trim(message) == "" and uploaded == [] and held == []) or socket.assigns.chat_sending do
      socket
    else
      # Consumed last-added first, so they are put back in the order they sat in the box.
      order = socket.assigns.uploads.images.entries |> Enum.with_index() |> Map.new(fn {entry, i} -> {entry.ref, i} end)

      images =
        socket
        |> consume_uploaded_entries(:images, fn %{path: path}, entry ->
          {:ok, {order[entry.ref], %{name: entry.client_name, data: File.read!(path)}}}
        end)
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(&elem(&1, 1))

      case Pipeline.send_message(socket.assigns.current_scope, run, message, images: images, attachments: held) do
        {:ok, _delivery, run} ->
          socket |> assign(:chat_input, "") |> assign(:held_images, []) |> assign(:image_error, nil) |> select(run)

        {:error, _reason} ->
          socket
      end
    end
  end

  defp select(socket, %Run{} = run) do
    run = run.id |> Pipeline.get_run() |> elem(1) |> Kernel.||(run)

    socket
    |> assign(:selected_run, run)
    |> assign(:runs, replace_run(socket.assigns.runs, run))
    |> assign_line(run)
    |> assign_run_events(load_run_events(run))
  end

  defp replace_run(runs, %Run{id: id} = run) do
    Enum.map(runs, fn existing -> if existing.id == id, do: %{run | role: existing.role}, else: existing end)
  end

  defp assign_defaults(socket) do
    socket
    |> assign_new(:selected_run, fn -> nil end)
    |> assign_new(:show_raw_log, fn -> false end)
    |> assign_new(:expanded_activities, fn -> MapSet.new() end)
    |> assign_new(:chat_input, fn -> "" end)
    |> assign_new(:held_images, fn -> [] end)
    |> assign_new(:chat_sending, fn -> false end)
    |> assign_new(:run_events, fn -> [] end)
    |> assign_new(:read_turns, fn -> %{} end)
    |> assign_new(:current_scope, fn -> nil end)
    |> assign_new(:senders, fn -> %{} end)
    |> assign_new(:line, fn -> nil end)
    |> assign_new(:usage_wait, fn -> nil end)
    |> assign_new(:plan_comments, fn -> [] end)
    |> assign_new(:missing_anchors, fn -> [] end)
    |> assign_new(:lifted_comments, fn -> [] end)
    |> assign_new(:tray_open, fn -> false end)
    |> assign_new(:review_tray, fn -> nil end)
    |> assign_new(:review_pane, fn -> false end)
    |> assign_new(:review_finding_comments, fn -> [] end)
    |> assign_new(:review_diff_comments, fn -> [] end)
    |> assign_new(:review_screen_comments, fn -> [] end)
    |> assign_new(:tray_error, fn -> nil end)
    |> assign_new(:closed, fn -> false end)
    |> assign_new(:questions, fn -> [] end)
    |> assign_new(:suggestions, fn -> %{} end)
    |> assign_new(:closed_reason, fn -> "The plan is approved, so this conversation is closed." end)
  end

  # The round is the conversation's own run's, so a page drawn for another run never shows its card here.
  defp round_of(round, %Run{id: run_id}), do: Enum.filter(round, &(&1.run_id == run_id))
  defp round_of(_round, nil), do: []

  # A person's turn, or Rail's past-answers reminder, may be a round going back; a human turn holding a plan round is not.
  defp answers(%Turn{author: :human, content: content}, questions), do: Question.parse_answers_message(content, questions)

  defp answers(%Turn{author: :reminder, label: "answered from past answers", content: content}, questions),
    do: Question.parse_answers_message(content, questions)

  defp answers(_msg, _questions), do: nil

  defp identifier(%{issue: %Issue{identifier: identifier}}), do: identifier
  defp identifier(_no_issue), do: nil

  # Only the Plan run's conversation is where plan comments wait to be sent.
  # Plan takes the reader's ticket, design and plan comments, a custom stage those on its file, and once the work
  # started the review agent does.
  defp assign_plan_comments(%{assigns: %{current_scope: %{user: %{}} = scope, task: task}} = socket) do
    if plan_run?(socket.assigns) or review_run?(socket.assigns) or custom_stage_run?(socket.assigns),
      do: assign(socket, :plan_comments, Pipeline.list_plan_comments(scope, task)),
      else: assign(socket, :plan_comments, [])
  end

  defp assign_plan_comments(socket), do: assign(socket, :plan_comments, [])

  # Only the Review lead's conversation is where finding, diff and screen comments wait to be sent.
  defp assign_review_comments(%{assigns: %{current_scope: %{user: %{}} = scope, task: task}} = socket) do
    if review_run?(socket.assigns) do
      socket
      |> assign(:review_finding_comments, Pipeline.list_finding_comments(scope, task))
      |> assign(:review_diff_comments, Pipeline.list_diff_comments(scope, task, unsent: true))
      |> assign(:review_screen_comments, Pipeline.list_screen_comments(scope, task))
    else
      no_review_comments(socket)
    end
  end

  defp assign_review_comments(socket), do: no_review_comments(socket)

  defp no_review_comments(socket) do
    socket
    |> assign(:review_finding_comments, [])
    |> assign(:review_diff_comments, [])
    |> assign(:review_screen_comments, [])
  end

  defp review_run?(%{selected_run: %Run{role_id: role_id}, roles_map: %{} = roles_map}),
    do: match?(%{stage: :review_lead}, roles_map[role_id])

  defp review_run?(_assigns), do: false

  defp custom_stage_run?(%{selected_run: %Run{role_id: role_id}, roles_map: %{} = roles_map}),
    do: match?(%{custom_stage: name} when is_binary(name), roles_map[role_id])

  defp custom_stage_run?(_assigns), do: false

  # Who the tray's comments go to, as its Send hint names them.
  defp tray_agent(assigns) do
    cond do
      review_run?(assigns) -> "The review agent"
      custom_stage_run?(assigns) -> assigns.roles_map[assigns.selected_run.role_id].name
      true -> "Plan"
    end
  end

  defp tray_message(:stage_running), do: "The Review lead is working. Send waits until it stops."

  defp tray_message(:fix_plan_waiting),
    do: "Nothing changed since the fix plan was saved. Approve the plan, change a ruling or add a comment."

  defp tray_message(:nothing_to_start), do: "There is nothing to send: the review is finished."
  defp tray_message(:dispatch_disabled), do: "Dispatch is off, so the Review lead was not resumed."
  defp tray_message(:ci_not_passed), do: "CI has not passed on the fix commit, so the review cannot finish yet."

  defp tray_message({:undecided_findings, count}),
    do: "#{count} #{if count == 1, do: "finding needs", else: "findings need"} a ruling before the review can finish."

  defp tray_message(:cleaned_up), do: "This task is cleaned up, so nothing more can be sent."

  defp tray_message({:issue_not_filed, title}), do: "Rail could not file the issue for “#{title}”. Nothing was sent."
  defp tray_message({:invalid_stage, stage}), do: "This task is at #{Task.stage_label(stage)}, not Review."

  # The log the component holds; the rendered lines and the turns read out of it
  # are both derived from it, so an appended batch only updates one list. The log
  # is what the agent's CLI wrote, so its backend reads it into lines before they
  # read as a conversation; lines Rail wrote itself pass through as they are.
  #
  # The log is parsed a turn at a time rather than all at once, because a turn is
  # one process's stream and its own self-contained NDJSON, and because that is
  # the only place the time of anything is known: the lines carry none.
  defp assign_run_events(socket, run_events) do
    socket = load_os_processes(socket, run_events)
    processes = socket.assigns.os_processes
    lines = Enum.map(run_events, & &1.line)

    cli = cli(socket.assigns)

    {turns, {_next_number, read}} =
      run_events
      |> group_by_turn()
      |> Enum.flat_map_reduce({1, %{}}, fn {os_process_id, [%{id: first} | _rest] = events}, {number, read} ->
        case Map.get(processes, os_process_id) do
          %OsProcess{kind: :agent} = os_process ->
            reading = read_on(socket.assigns.read_turns[{first, cli}], events, socket.assigns)
            {[turn_start(os_process, number) | reading.turns], {number + 1, Map.put(read, {first, cli}, reading)}}

          %OsProcess{} = os_process ->
            {command_turn(os_process, events, socket), {number, read}}

          nil ->
            reading = read_on(socket.assigns.read_turns[{first, cli}], events, socket.assigns)
            {reading.turns, {number, Map.put(read, {first, cli}, reading)}}
        end
      end)

    turns = if no_screen?(socket.assigns), do: mark_skipped_design(turns), else: turns

    socket
    |> assign_senders(turns)
    |> assign(:account, latest_account(processes))
    |> assign(:run_events, run_events)
    |> assign(:read_turns, read)
    |> assign(:log_lines, lines)
    |> assign(:turns, turns)
    |> assign_elapsed(Map.values(processes))
  end

  defp plan_run?(%{selected_run: %Run{role_id: role_id}, roles_map: %{} = roles_map}),
    do: match?(%{stage: :plan}, roles_map[role_id])

  defp plan_run?(_assigns), do: false

  # Only a Plan run that has stopped with no options saved had no screen; while it works the
  # Designer may still be on its way, so order of hand-offs proves nothing.
  defp no_screen?(%{selected_run: %Run{} = run, task: task} = assigns) do
    plan_run?(assigns) and not Run.running?(run) and
      not match?(%{options: [_first | _rest]}, Pipeline.read_design(task, pages: false))
  end

  defp no_screen?(_assigns), do: false

  # The line sits before the Architect's, unless a Designer line already says what happened.
  defp mark_skipped_design(turns) do
    skipped = %Turn{author: :subagent, label: "designer", content: "no screen changes in this task", status: :skipped}

    cond do
      Enum.any?(turns, &match?(%Turn{author: :subagent, label: "designer"}, &1)) ->
        turns

      index = Enum.find_index(turns, &match?(%Turn{author: :subagent, label: "architect"}, &1)) ->
        List.insert_at(turns, index, skipped)

      true ->
        turns
    end
  end

  # A conversation from before Plan worked alone still names the subagents it led.
  defp plan_subagent_name(label),
    do: label |> String.split(~r/[-_\s]+/, trim: true) |> Enum.map_join(" ", &String.capitalize/1)

  # What the subagent's saves came to, read off its own tool calls: a refused save saved nothing.
  defp subagent_saved(%Turn{status: :skipped}), do: "skipped"

  defp subagent_saved(%Turn{turns: turns, status: status}) do
    steps = for %Turn{author: :activity, content: content} <- turns, step <- tool_steps(content, ""), do: step

    saved = fn name ->
      Enum.count(steps, &(&1.name == name and not &1.error?)) - Enum.count(steps, &(&1.name == name and &1.error?))
    end

    keys = for %{name: "save_design_option", error?: false, detail: key} <- steps, uniq: true, do: key
    options = min(length(keys), saved.("save_design_option"))

    [
      saved.("save_ticket") > 0 && "ticket saved",
      (options > 0 and status in [:running, :failed]) && "#{options} of 3",
      (options > 0 and status == :done) && if(options == 1, do: "1 option", else: "#{options} options"),
      saved.("save_plan") > 0 && "plan saved"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  # Looked up once per person, so a batch of lines from someone already known reads
  # nothing; one who has since gone is remembered as gone.
  defp assign_senders(socket, turns) do
    known = socket.assigns.senders
    missing = for %Turn{sender_id: id} when is_binary(id) <- turns, not Map.has_key?(known, id), uniq: true, do: id

    if missing == [] do
      socket
    else
      found = socket.assigns.current_scope |> Users.list_users_by_ids(missing) |> Map.new(&{&1.id, &1.name || &1.login})
      assign(socket, :senders, known |> Map.merge(Map.new(missing, &{&1, nil})) |> Map.merge(found))
    end
  end

  defp reader_id(%{user: %{id: id}}), do: id
  defp reader_id(_no_reader), do: nil

  # A line with no sender predates them or was written by Rail for a human, and
  # reads as it always has.
  defp sender_label(%Turn{sender_id: nil}, _reader_id, _senders), do: "You"
  defp sender_label(%Turn{sender_id: reader_id}, reader_id, _senders), do: "You"
  defp sender_label(%Turn{sender_id: sender_id}, _reader_id, senders), do: senders[sender_id] || "Someone"

  # What a waiting run waits on, its place in the line or the accounts it waits
  # for, read for the run being read rather than for every line appended to it.
  defp assign_line(socket, %Run{status: :waiting_for_usage} = run) do
    wait =
      case Tools.get_usage_wait(run) do
        {:ok, wait} -> wait
        {:error, :not_waiting} -> nil
      end

    socket
    |> assign(:line, nil)
    |> assign(:usage_wait, wait)
  end

  defp assign_line(socket, %Run{} = run) do
    line =
      with :waiting <- Run.state(run), {:ok, line} <- Tools.get_queue_position(run), do: line, else: (_not_in_line -> nil)

    socket
    |> assign(:line, line)
    |> assign(:usage_wait, nil)
  end

  defp assign_line(socket, nil) do
    socket
    |> assign(:line, nil)
    |> assign(:usage_wait, nil)
  end

  # The conversation is on the account its latest placed turn ran on.
  defp latest_account(processes) do
    processes
    |> Map.values()
    |> Enum.filter(&match?(%OsProcess{kind: :agent, backend: %Backend{}}, &1))
    |> Enum.max_by(&{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id}, fn -> nil end)
    |> then(&(&1 && &1.backend))
  end

  defp turn_account(%OsProcess{backend: %Backend{} = backend}), do: backend
  defp turn_account(_unplaced), do: nil

  defp format_window(%{label: label, remaining_percent: percent}), do: "#{label} #{round(percent)}%"

  defp window_tone(%{remaining_percent: percent}) do
    cond do
      percent >= 30 -> "text-emerald-600 dark:text-emerald-400"
      percent >= 10 -> "text-amber-600 dark:text-amber-400"
      true -> "text-red-600 dark:text-red-400"
    end
  end

  # A command's output is read as it was written. Lines Rail wrote while it ran
  # are not its output, so they follow it as themselves.
  defp command_turn(%OsProcess{} = os_process, events, socket) do
    {output, interjected} = Enum.split_with(events, &(turn_id(&1) == os_process.id))

    turn = %Turn{
      author: :command,
      content: output |> Enum.map_join("\n", & &1.line) |> Tools.plain_text(),
      at: os_process.started_at,
      duration_seconds: OsProcess.duration_seconds(os_process),
      process: os_process
    }

    [turn | read_on(nil, interjected, socket.assigns).turns]
  end

  # Consecutive events of one process are one turn. Rail writes lines of its own
  # with no process behind them; they belong to the turn they interrupted rather
  # than to one of their own.
  defp group_by_turn(run_events) do
    run_events
    |> Enum.chunk_while(
      nil,
      fn event, current ->
        case {current, turn_id(event)} do
          {nil, id} -> {:cont, {id, [event]}}
          {{id, events}, nil} -> {:cont, {id, [event | events]}}
          {{id, events}, id} -> {:cont, {id, [event | events]}}
          {done, id} -> {:cont, finish_turn(done), {id, [event]}}
        end
      end,
      fn
        nil -> {:cont, []}
        current -> {:cont, finish_turn(current), []}
      end
    )
    |> Enum.reject(&(&1 == []))
    |> merge_turns()
  end

  defp finish_turn({id, events}), do: {id, Enum.reverse(events)}

  # Plan's worktree setup writes beside its agent, so one process's lines can come back after another's: they are
  # still the one turn, read where it first appeared, so the agent's stream is parsed whole.
  defp merge_turns(turns) do
    {order, merged} =
      turns
      |> Enum.with_index()
      |> Enum.reduce({[], %{}}, fn {{id, events}, index}, {order, merged} ->
        key = id || {:rail, index}

        case merged do
          %{^key => {^id, earlier}} -> {order, Map.put(merged, key, {id, earlier ++ events})}
          %{} -> {[key | order], Map.put(merged, key, {id, events})}
        end
      end)

    order |> Enum.reverse() |> Enum.map(&Map.fetch!(merged, &1))
  end

  # Lines broadcast to an open conversation are whatever the writer sent, which
  # is not always a full row, so the turn is read off the event rather than
  # assumed onto it.
  defp turn_id(event), do: Map.get(event, :os_process_id)

  defp turn_start(%OsProcess{status: status} = os_process, number)
       when status in [:waiting_for_resources, :waiting_for_usage] do
    %Turn{author: :turn_start, content: "Turn #{number}", at: os_process.queued_at, process: os_process}
  end

  defp turn_start(%OsProcess{} = os_process, number) do
    %Turn{
      author: :turn_start,
      content: "Turn #{number}",
      at: os_process.started_at,
      duration_seconds: OsProcess.duration_seconds(os_process),
      process: os_process
    }
  end

  # The processes are the run's turns, and there are only ever a handful, so they
  # are read once and again only when a turn nobody has seen shows up.
  defp load_os_processes(socket, run_events) do
    held = socket.assigns[:os_processes] || %{}
    seen = run_events |> Enum.map(&turn_id/1) |> Enum.reject(&is_nil/1) |> MapSet.new()

    if held != %{} and Enum.all?(seen, &Map.has_key?(held, &1)) and not stale?(held) do
      assign(socket, :os_processes, held)
    else
      assign(socket, :os_processes, read_os_processes(socket.assigns.selected_run))
    end
  end

  # A turn still going or waiting has no duration yet, so its row is re-read
  # rather than trusted to still say what it said.
  defp stale?(processes) do
    Enum.any?(
      Map.values(processes),
      &(&1.status in [:waiting_for_resources, :waiting_for_usage, :starting, :running])
    )
  end

  # With their accounts, which every turn line names.
  defp read_os_processes(%Run{id: run_id}) do
    [run_id: run_id, preload: [:backend]] |> Tools.list_os_processes() |> Map.new(&{&1.id, &1})
  end

  defp read_os_processes(_no_run), do: %{}

  # The run's own `started_at` is reset by every turn, so the total comes from the
  # turns themselves. What is already settled is a number; what is still running
  # has to keep counting in the browser, so it goes over as the time it began.
  defp assign_elapsed(socket, processes) do
    {running, settled} = Enum.split_with(processes, &(&1.status in [:starting, :running]))
    settled_seconds = OsProcess.total_duration_seconds(settled)
    running_since = running |> Enum.map(& &1.started_at) |> Enum.min(DateTime, fn -> nil end)

    socket
    |> assign(:settled_seconds, settled_seconds)
    |> assign(:running_since, running_since)
    |> assign(:elapsed_seconds, settled_seconds + OsProcess.total_duration_seconds(running))
  end

  defp cli(%{selected_run: %Run{role_id: role_id}, roles_map: %{} = roles_map}) do
    case roles_map do
      %{^role_id => %{cli: cli}} -> cli
      _unknown_role -> nil
    end
  end

  defp cli(_no_run), do: nil

  # A turn is kept as it was read, keyed by its first line and the CLI that reads it, and a turn that has
  # grown is read on from where it was left: a run's log is appended to for as
  # long as it runs, and reading all of it for each line added is what a long
  # run cannot afford. One whose lines are not the ones kept is read afresh.
  defp read_on(%{count: count, last: last} = kept, events, assigns) do
    if match?(%{id: ^last}, Enum.at(events, count - 1)),
      do: read_more(kept, Enum.drop(events, count)),
      else: read_on(nil, events, assigns)
  end

  defp read_on(nil, events, assigns) do
    read_more(%{count: 0, last: nil, cli: cli(assigns), stream: nil, lines: [], turns: []}, events)
  end

  defp read_more(kept, []), do: kept

  defp read_more(%{cli: nil} = kept, fresh), do: reread(kept, fresh, nil, Enum.map(fresh, & &1.line))

  defp read_more(%{cli: cli, stream: stream} = kept, fresh) do
    stream = Tools.parse_stream(cli, Enum.map(fresh, & &1.line), from: stream && %{stream | logs: []})
    reread(kept, fresh, stream, stream.logs)
  end

  defp reread(kept, fresh, stream, readable) do
    lines = kept.lines ++ readable

    %{
      kept
      | count: kept.count + length(fresh),
        last: List.last(fresh).id,
        stream: stream,
        lines: lines,
        turns: Pipeline.parse_transcript(lines)
    }
  end

  defp load_run_events(%Run{} = run), do: Pipeline.list_run_events(run)
  defp load_run_events(_no_run), do: []

  # The page's tab says which run is being read, and a role with no run yet reads
  # as nothing. Rendered without one, the most recent run is what to show.
  defp pick_run(runs, {:ok, %Run{id: id}}), do: Enum.find(runs, &(&1.id == id))
  defp pick_run(_runs, {:ok, nil}), do: nil
  defp pick_run(runs, :error), do: List.last(runs)

  defp sort_runs(runs) do
    Enum.sort_by(runs, &{&1.started_at || &1.inserted_at, &1.inserted_at, &1.id})
  end

  defp selected_role(%Run{role_id: role_id}, roles_map), do: resolve_role(role_id, roles_map)

  # Only the stage the task is in can be entered again without moving the task.
  # The run belongs to the stage the task is at, Review's being the Review lead's.
  defp retryable?(%Run{role_id: role_id} = run, %Task{} = task, %{} = roles_map) do
    if curator?(run, roles_map),
      do: task.stage == :finalize and is_nil(task.merged_at) and Run.state(run) == :failed,
      else:
        not Run.running?(run) and not Run.resumable?(run) and match?(%Role{}, roles_map[role_id]) and
          Task.works_stage?(task, roles_map[role_id])
  end

  defp curator?(%Run{role_id: role_id}, roles_map), do: match?(%Role{stage: :curator}, roles_map[role_id])

  defp retry(scope, %Run{} = run, %Task{} = task, roles_map) do
    if curator?(run, roles_map),
      do: Pipeline.retry_run(scope, run),
      else: Pipeline.enter_stage(task, Task.current_stage(task))
  end

  # A queued picture reads as a count, not as the path the agent is told to open.
  defp queued_label(pending) do
    {words, files} = Pipeline.split_message_images(pending)

    case {words, length(files)} do
      {words, 0} -> "\"#{words}\""
      {"", count} -> picture_count(count)
      {words, count} -> "\"#{words}\" + #{picture_count(count)}"
    end
  end

  defp picture_count(1), do: "1 picture"
  defp picture_count(count), do: "#{count} pictures"

  defp restore_draft("", draft), do: draft
  defp restore_draft(queued, draft) when draft in [nil, ""], do: queued
  defp restore_draft(queued, draft), do: "#{queued}\n\n#{draft}"

  defp resolve_role(role_id, roles_map) do
    if is_map(roles_map) and Map.has_key?(roles_map, role_id) do
      role = Map.get(roles_map, role_id)

      %{
        id: role_id,
        name: role.name,
        icon_name: Map.get(role, :icon_name, "pi-terminal-window"),
        model: Map.get(role, :model)
      }
    else
      %{id: role_id, name: format_role_id(role_id), icon_name: "pi-terminal-window", model: nil}
    end
  end

  defp format_role_id(role_id) do
    role_id
    |> to_string()
    |> String.split("_")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp format_started_at(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_started_at(_not_running), do: nil

  # An activity turn is `[tool] Name summary` lines, as the backends write them,
  # with `[tool error name] detail` where a call failed. Older logs name the tool
  # in the bracket for a call too, `[tool read_file] summary`, or not at all.
  defp tool_steps(text, worktree_path) do
    text
    |> to_string()
    |> String.split("\n", trim: true)
    |> Enum.map(&tool_step(&1, worktree_path))
  end

  defp tool_step(line, worktree_path) do
    case Regex.run(~r/^\[tool( error)?(?: ([^\]]+))?\]\s*(.*)$/s, line) do
      [_line, error, "", rest] when error != "" -> %{name: nil, detail: rest, error?: true}
      [_line, error, "", rest] -> rest |> split_tool_name() |> step(error != "", worktree_path)
      [_line, error, name, rest] -> step({name, rest}, error != "", worktree_path)
      nil -> %{name: nil, detail: line, error?: false}
    end
  end

  defp split_tool_name(rest) do
    case String.split(rest, " ", parts: 2) do
      [name, detail] -> {name, detail}
      [name] -> {name, ""}
    end
  end

  # Rail's own tools read by their names, without the server they came through.
  defp step({name, detail}, error?, worktree_path) do
    %{name: String.replace_prefix(name, "mcp__rail__", ""), detail: relative_to(detail, worktree_path), error?: error?}
  end

  # Paths inside the task's worktree read shorter from its root.
  defp relative_to(detail, worktree_path) do
    String.replace(detail, String.trim_trailing(worktree_path, "/") <> "/", "")
  end

  # Which tools ran, in the order they first ran, with how many times each did.
  defp tool_names_summary(steps) do
    names = steps |> Enum.map(& &1.name) |> Enum.reject(&is_nil/1)
    counts = Enum.frequencies(names)

    names
    |> Enum.uniq()
    |> Enum.map_join(", ", fn name ->
      if counts[name] == 1, do: name, else: "#{name} ×#{counts[name]}"
    end)
  end

  defp tool_icon(name) do
    case name |> to_string() |> String.downcase() do
      n when n in ["read", "read_file", "view_file"] ->
        "pi-file-text"

      n when n in ["write", "edit", "multiedit", "notebookedit", "write_to_file", "replace_file_content"] ->
        "pi-pencil-simple"

      n when n in ["bash", "run_command", "runcommand"] ->
        "pi-terminal-window"

      n when n in ["grep", "glob", "grep_search", "find_by_name"] ->
        "pi-magnifying-glass"

      n when n in ["webfetch", "websearch", "fetch_url", "read_url_content"] ->
        "pi-globe"

      n when n in ["task", "agent"] ->
        "pi-robot"

      n when n in ["todowrite"] ->
        "pi-list-checks"

      _other ->
        "pi-wrench"
    end
  end

  defp raw_log_color_class(line) do
    cond do
      String.starts_with?(line, ["[error", "[stderr", "[denied"]) ->
        "text-red-400"

      String.starts_with?(line, "[tool") ->
        "text-cyan-300"

      String.starts_with?(line, ["[human", "[USER_ANSWER"]) ->
        "text-amber-300"

      String.starts_with?(line, ["[rail", "[run", "[init", "[result", "[reattach"]) ->
        "text-green-400"

      true ->
        "text-zinc-300"
    end
  end

  defp command_label(%OsProcess{kind: :setup}), do: "Worktree setup"
  defp command_label(%OsProcess{kind: :ci, platform: :web}), do: "CI"
  defp command_label(%OsProcess{kind: :ci, platform: platform}), do: "CI · #{platform_label(platform)}"
  defp command_label(%OsProcess{kind: :check, platform: platform}), do: "Platform check · #{platform_label(platform)}"

  defp platform_label(:web), do: "web"
  defp platform_label(:ios), do: "iOS"
  defp platform_label(:android), do: "Android"

  defp command_status(%OsProcess{status: :waiting_for_resources}, _running), do: "Waiting for resources"
  defp command_status(%OsProcess{}, true), do: "Running"
  defp command_status(%OsProcess{exit_code: 0}, false), do: "Passed"
  defp command_status(%OsProcess{exit_code: 124}, false), do: "Timed out"
  defp command_status(%OsProcess{exit_code: code}, false) when is_integer(code) and code > 0, do: "Failed · exit #{code}"
  defp command_status(%OsProcess{}, false), do: "Stopped"

  # --- Account Chip Subcomponent ---

  attr :account, :any, required: true, doc: "the account the conversation is on, or nil before it has one"
  attr :model, :string, default: nil

  defp account_chip(%{account: %Backend{} = account} = assigns) do
    assigns = assign(assigns, :window, Backend.calculate_standing(account, assigns.model).tightest)

    ~H"""
    <span
      id="conversation-account"
      data-qa="conversation-account"
      title={Backend.display_name(@account)}
      class="ml-auto min-w-0 inline-flex items-center gap-1.5 rounded-md bg-slate-100 dark:bg-slate-800 ring-1 ring-inset ring-slate-200 dark:ring-slate-700 px-1.5 py-0.5 text-[11px] text-slate-700 dark:text-slate-200"
    >
      <.icon name="pi-terminal-window" class="h-3.5 w-3.5 shrink-0 text-slate-400" />
      <span class="truncate">{account_name(@account)}</span>
      <span
        :if={@window}
        data-qa="conversation-account-window"
        class={["shrink-0 tabular-nums", window_tone(@window)]}
      >
        {format_window(@window)}
      </span>
    </span>
    """
  end

  defp account_chip(assigns) do
    ~H"""
    <span
      id="conversation-account"
      data-qa="conversation-account"
      class="ml-auto shrink-0 inline-flex items-center gap-1 rounded-md border border-dashed border-slate-300 dark:border-slate-600 px-1.5 py-0.5 text-[11px] text-slate-500 dark:text-slate-400"
    >
      <.icon name="pi-terminal-window" class="h-3.5 w-3.5" />no account yet
    </span>
    """
  end

  # The conversation header has room for little beside the role and its model, so
  # an account goes by what tells it apart, with its CLI in the title.
  defp account_name(%Backend{} = account), do: Backend.short_name(account) || Backend.cli_name(account.name)

  # --- Usage Card Subcomponent ---

  attr :wait, :map, required: true
  attr :target, :any, required: true

  # A conversation already on an account waits for that one alone; a new one waits
  # for whichever offering its model resets first.
  defp usage_card(%{wait: %{pinned: %Backend{} = pinned}} = assigns) do
    assigns = assign(assigns, :pinned, pinned)

    ~H"""
    <div
      id="usage-wait-card"
      data-qa="usage-wait-card"
      class="rounded-lg border border-violet-300 dark:border-violet-500/30 bg-violet-50 dark:bg-violet-950/20 text-xs"
    >
      <p class="flex items-center gap-2 px-3 pt-2 pb-1.5 font-semibold text-violet-700 dark:text-violet-300">
        <.icon name="pi-gauge" class="h-4 w-4 shrink-0" />
        <span class="min-w-0 truncate" title={Backend.display_name(@pinned)}>
          This conversation lives on the {account_name(@pinned)} account
        </span>
        <button
          type="button"
          id="usage-wait-stop"
          data-qa="usage-wait-stop"
          phx-click="stop_run"
          phx-target={@target}
          class="ml-auto inline-flex items-center gap-1 shrink-0 font-semibold text-red-600 dark:text-red-500 hover:underline cursor-pointer"
        >
          <.icon name="pi-stop-fill" class="h-3.5 w-3.5" />Stop
        </button>
      </p>
      <ul class="border-t border-violet-200 dark:border-violet-500/20">
        <.usage_account :for={account <- @wait.accounts} account={account} earliest={@wait.resets_at} />
      </ul>
    </div>
    """
  end

  defp usage_card(assigns) do
    ~H"""
    <div
      id="usage-wait-card"
      data-qa="usage-wait-card"
      class="rounded-lg border border-violet-300 dark:border-violet-500/30 bg-violet-50 dark:bg-violet-950/20"
    >
      <p class="flex items-center gap-2 px-3 pt-2.5 pb-2 text-xs font-semibold text-violet-700 dark:text-violet-300">
        <.icon name="pi-gauge" class="h-4 w-4 shrink-0" />
        <span class="min-w-0">{@wait.model} is used up on every signed-in account</span>
      </p>
      <ul class="border-t border-violet-200 dark:border-violet-500/20 divide-y divide-slate-200 dark:divide-slate-700/60 text-xs">
        <.usage_account :for={account <- @wait.accounts} account={account} earliest={@wait.resets_at} />
      </ul>
    </div>
    """
  end

  attr :account, :map, required: true
  attr :earliest, :any, default: nil

  defp usage_account(%{account: %{waited_on?: false}} = assigns) do
    ~H"""
    <li
      data-qa="usage-wait-account"
      data-waited-on="false"
      class="grid grid-cols-[1fr_auto_auto] items-center gap-x-3 px-3 py-2 text-slate-400 dark:text-slate-500"
    >
      <span class="min-w-0 truncate">{Backend.display_name(@account.backend)}</span>
      <span>{if @account.backend.status == :unavailable, do: "unavailable", else: "signed out"}</span>
      <span class="whitespace-nowrap">not waited on</span>
    </li>
    """
  end

  defp usage_account(assigns) do
    assigns =
      assign(assigns, :earliest?, assigns.account.resets_at != nil and assigns.account.resets_at == assigns.earliest)

    ~H"""
    <li
      data-qa="usage-wait-account"
      data-waited-on="true"
      class="grid grid-cols-[1fr_auto_auto] items-center gap-x-3 px-3 py-2"
    >
      <span class="min-w-0 truncate font-medium text-slate-900 dark:text-slate-100">
        {Backend.display_name(@account.backend)}
      </span>
      <span class={["tabular-nums", @account.window && window_tone(@account.window)]}>
        {@account.window && format_window(@account.window)}
      </span>
      <span
        :if={@account.resets_at}
        id={"usage-reset-#{@account.backend.id}"}
        data-qa="usage-wait-reset"
        data-earliest={to_string(@earliest?)}
        phx-hook="LocalResetTime"
        data-at={DateTime.to_iso8601(@account.resets_at)}
        class={[
          "whitespace-nowrap",
          @earliest? && "font-semibold text-violet-700 dark:text-violet-300",
          not @earliest? && "text-slate-500 dark:text-slate-400"
        ]}
      >
        resets {Calendar.strftime(@account.resets_at, "%a %-d, %-I:%M %p")}
      </span>
      <span
        :if={is_nil(@account.resets_at)}
        class="whitespace-nowrap text-slate-500 dark:text-slate-400"
      >
        has room again
      </span>
    </li>
    """
  end
end
