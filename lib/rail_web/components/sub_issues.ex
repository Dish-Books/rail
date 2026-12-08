defmodule RailWeb.Components.SubIssues do
  @moduledoc """
  An issue's sub-issues on its page and its task's Issue tab: blockers, Start or task, status, assignee and cycle.
  It reads and writes them itself; the page forwards what it cannot pass with `RailWeb.Utils.UpdateSubIssues`.
  """
  use RailWeb, :live_component

  import RailWeb.Utils.StartIssue

  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.Task
  alias RailWeb.Components.StatusPicker

  @child_preload [
    :project,
    :owner_user,
    task: [:rounds, :coderabbit_reviews, runs: [:role, :questions], parent_task: [children: :issue]]
  ]

  def mount(socket) do
    socket =
      socket
      |> assign(:issue, nil)
      |> assign(:children, [])
      |> assign(:fingerprint, nil)
      |> assign(:blockers, %{})
      |> assign(:cycles, nil)
      |> assign(:starting, MapSet.new())
      |> assign(:errors, %{})
      |> assign(:open_menu, nil)

    {:ok, socket}
  end

  def update(%{changed_issue_id: changed_id}, socket) do
    blocker_ids = for {_child_id, entries} <- socket.assigns.blockers, %{issue: %Issue{id: id}} <- entries, do: id

    socket =
      cond do
        changed_id in Enum.map(socket.assigns.children, & &1.id) -> socket |> load_children() |> read_blockers()
        changed_id in blocker_ids -> read_blockers(socket)
        true -> socket
      end

    {:ok, socket}
  end

  def update(%{changed_relation_ids: ids}, socket) do
    if Enum.any?(socket.assigns.children, &(&1.id in ids)), do: {:ok, read_blockers(socket)}, else: {:ok, socket}
  end

  def update(%{changed_task_id: task_id}, socket) do
    task_ids = for %Issue{task: %Task{id: id}} <- socket.assigns.children, do: id
    if task_id in task_ids, do: {:ok, load_children(socket)}, else: {:ok, socket}
  end

  def update(%{reload_cycles: true}, socket), do: {:ok, read_cycles(socket)}

  def update(%{issue: %Issue{id: issue_id} = issue} = assigns, socket) do
    fingerprint =
      for child <- Issue.calculate_children(issue),
          do: {child.id, child.updated_at, child.state, child.owner_user_id, child.cycle_id, child.task && child.task.id}

    socket =
      if match?(%Issue{id: ^issue_id}, socket.assigns.issue),
        do: socket,
        else: forget_shown(socket)

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:issue, issue)
      |> assign(:current_scope, assigns.current_scope)
      |> assign(:assignees, assigns.assignees)
      |> assign(:read_only, assigns.read_only)

    socket = if assigns.read_only, do: assign(socket, :open_menu, nil), else: socket
    socket = if is_nil(socket.assigns.cycles), do: read_cycles(socket), else: socket

    socket =
      if fingerprint == socket.assigns.fingerprint,
        do: socket,
        else: socket |> assign(:fingerprint, fingerprint) |> load_children() |> read_blockers()

    {:ok, socket}
  end

  def render(assigns) do
    {done, total} = Issue.calculate_sub_issue_count(%{assigns.issue | children: assigns.children})

    assigns =
      assigns
      |> assign(:count, "#{done}/#{total}")
      |> assign(:cycle_options, Enum.reject(assigns.cycles, &(&1.status == :ended)))

    ~H"""
    <section
      id={@id}
      class="space-y-2"
      phx-window-keydown={@open_menu && "close"}
      phx-key="Escape"
      phx-target={@myself}
    >
      <h2 class="flex items-center gap-2 text-sm font-semibold text-slate-900 dark:text-slate-100">
        <span>Sub-issues</span>
        <span class="text-xs font-normal text-slate-500 dark:text-slate-400">{@count}</span>
      </h2>
      <div class="rounded-xl border border-slate-200 dark:border-slate-700 divide-y divide-slate-200 dark:divide-slate-800">
        <.row
          :for={child <- @children}
          issue={child}
          myself={@myself}
          current_scope={@current_scope}
          open_blockers={Issue.calculate_open_blockers(Map.get(@blockers, child.id, []))}
          assignees={@assignees}
          cycles={@cycles}
          cycle_options={@cycle_options}
          editable={!@read_only}
          starting={MapSet.member?(@starting, child.id)}
          error={error_text(@errors[child.id])}
          open_menu={open_menu(@open_menu, child.id)}
        />
      </div>
    </section>
    """
  end

  def handle_event(_event, _params, %{assigns: %{read_only: true}} = socket), do: {:noreply, socket}

  def handle_event("toggle_menu", %{"issue_id" => issue_id, "kind" => kind}, socket) when kind in ["owner", "cycle"] do
    wanted = {issue_id, String.to_existing_atom(kind)}
    open = if socket.assigns.open_menu == wanted or is_nil(child(socket, issue_id)), do: nil, else: wanted
    {:noreply, assign(socket, :open_menu, open)}
  end

  def handle_event("close", _params, socket), do: {:noreply, assign(socket, :open_menu, nil)}

  def handle_event("start_sub_issue", %{"issue_id" => issue_id}, socket) do
    %{current_scope: scope, starting: starting} = socket.assigns

    if child(socket, issue_id) && not MapSet.member?(starting, issue_id) do
      socket =
        socket
        |> assign(:starting, MapSet.put(starting, issue_id))
        |> update(:errors, &Map.delete(&1, issue_id))
        |> start_async({:start, issue_id}, fn ->
          Rail.TaskSupervisor
          |> Elixir.Task.Supervisor.async_nolink(fn -> start_issue(scope, issue_id) end)
          |> Elixir.Task.await(:infinity)
        end)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_event("assign_sub_issue", %{"issue_id" => issue_id, "user_id" => user_id}, socket) do
    owner_id = if user_id == "", do: nil, else: user_id

    with %Issue{} = child <- child(socket, issue_id),
         true <- is_nil(owner_id) or Enum.any?(socket.assigns.assignees, &(&1.id == owner_id)) do
      result = Issues.assign_issue(socket.assigns.current_scope, child, owner_id)
      {:noreply, settle(socket, issue_id, result, &assign_error/1)}
    else
      _not_shown -> {:noreply, socket}
    end
  end

  def handle_event("set_sub_issue_cycle", %{"issue_id" => issue_id, "cycle_id" => cycle_id}, socket) do
    case child(socket, issue_id) do
      %Issue{} = child ->
        result = Issues.set_issue_cycle(socket.assigns.current_scope, child, if(cycle_id == "", do: nil, else: cycle_id))
        {:noreply, settle(socket, issue_id, result, &cycle_error/1)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_async({:start, issue_id}, result, socket) do
    error =
      case result do
        {:ok, {:ok, %Task{}}} -> nil
        {:ok, {:error, :not_found}} -> "Did not start. It is finished or no longer in this project."
        {:ok, {:error, message}} when is_binary(message) -> "Did not start. #{message}"
        {:exit, _reason} -> "Did not finish starting. Try again."
      end

    socket = socket |> update(:starting, &MapSet.delete(&1, issue_id)) |> load_children()

    task_id =
      case child(socket, issue_id) do
        %Issue{task: %Task{id: id}} -> id
        _no_task_or_gone -> nil
      end

    socket =
      if error,
        do: update(socket, :errors, &Map.put(&1, issue_id, {:start, error, task_id})),
        else: update(socket, :errors, &Map.delete(&1, issue_id))

    {:noreply, socket}
  end

  def handle_async(:blockers, {:ok, found}, socket),
    do: {:noreply, assign(socket, :blockers, Map.new(found, fn {id, %{blocked_by: entries}} -> {id, entries} end))}

  def handle_async(:blockers, _failed, socket), do: {:noreply, socket}

  attr :issue, Issue, required: true
  attr :myself, :any, required: true
  attr :current_scope, :any, required: true
  attr :open_blockers, :list, required: true
  attr :assignees, :list, required: true
  attr :cycles, :list, required: true
  attr :cycle_options, :list, required: true
  attr :editable, :boolean, required: true
  attr :starting, :boolean, required: true
  attr :error, :string, default: nil
  attr :open_menu, :atom, default: nil

  defp row(%{issue: issue} = assigns) do
    task = issue.task && %{issue.task | issue: issue}
    run = task && Task.stage_run(task)
    offer = Issue.calculate_start_offer(issue)
    owner_locked = match?(%Task{parent_task_id: id} when is_binary(id), issue.task)
    show_owner_menu = assigns.editable and not owner_locked

    assigns =
      assigns
      |> assign(:key, "issue-sub-issues-#{issue.identifier}")
      |> assign(:task, task)
      |> assign(:run, run && %{run | task: task})
      |> assign(:style, task && run_state_style(run && %{run | task: task}, task))
      |> assign(:show_start, assigns.editable and offer == :start)
      |> assign(:start_label, if(assigns.starting, do: "Starting", else: "Start"))
      |> assign(:show_no_task, offer == :no_task)
      |> assign(:finished, Issue.finished_state?(issue.state))
      |> assign(:owner_locked, owner_locked)
      |> assign(:show_owner_menu, show_owner_menu)
      |> assign(:owner_menu_open, show_owner_menu and assigns.open_menu == :owner)
      |> assign(:cycle_menu_open, assigns.editable and assigns.open_menu == :cycle)
      |> assign(:cycle, Enum.find(assigns.cycles, &(&1.id == issue.cycle_id)))
      |> assign(:owner_name, if(issue.owner_user, do: user_name(issue.owner_user), else: "Unassigned"))

    ~H"""
    <div
      id={@key}
      class="group relative px-4 py-2.5 hover:bg-slate-50 dark:hover:bg-slate-800/60"
    >
      <div class="flex items-center gap-3 min-h-7">
        <div :if={@editable} class="relative z-10 flex">
          <.live_component
            module={StatusPicker}
            id={"#{@key}-status"}
            issue={@issue}
            current_scope={@current_scope}
          />
        </div>
        <span
          :if={!@editable}
          id={"#{@key}-status"}
          title={Issue.calculate_status_name(@issue)}
          class="flex items-center justify-center w-4 shrink-0"
        >
          <.status_icon state={Issue.calculate_shown_state(@issue)} />
          <span class="sr-only">{Issue.calculate_status_name(@issue)}</span>
        </span>
        <span class="w-14 shrink-0 text-xs font-mono text-slate-500 dark:text-slate-400">
          {@issue.identifier}
        </span>
        <.link
          navigate={~p"/issues/#{@issue.identifier}"}
          id={"#{@key}-link"}
          title={@issue.title}
          class={[
            "min-w-0 flex-1 truncate text-sm font-medium after:absolute after:inset-0 rounded focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500",
            if(@finished,
              do: "text-slate-500 dark:text-slate-400",
              else: "text-slate-900 dark:text-slate-100"
            )
          ]}
        >
          {@issue.title}
        </.link>
        <.link
          :if={@style}
          navigate={~p"/tasks/#{@task.id}"}
          id={"#{@key}-task"}
          title={stage_label(@task, @run)}
          class={[
            "relative z-10 inline-flex items-center gap-1.5 h-6 px-2 rounded-full border text-xs font-medium whitespace-nowrap min-w-0 max-w-56 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500",
            @style.chip_class
          ]}
        >
          <.icon name={@style.icon} class="h-3.5 w-3.5 shrink-0" />
          <span class="truncate">{stage_label(@task, @run)}</span>
        </.link>
        <button
          :if={@show_start}
          type="button"
          id={"#{@key}-start"}
          phx-click="start_sub_issue"
          phx-value-issue_id={@issue.id}
          phx-target={@myself}
          aria-label={"#{@start_label} #{@issue.identifier}"}
          aria-disabled={@starting && "true"}
          class={[
            "relative z-10 shrink-0 inline-flex items-center gap-1.5 h-7 px-2.5 rounded-lg text-xs font-semibold focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500",
            if(@starting,
              do:
                "border border-blue-600/60 dark:border-blue-500/60 bg-blue-50 dark:bg-blue-950/50 text-blue-800 dark:text-blue-200 cursor-wait",
              else: "bg-blue-600 dark:bg-blue-500 text-white hover:opacity-90 cursor-pointer"
            )
          ]}
        >
          <span
            :if={@starting}
            class="inline-block animate-spin h-3 w-3 border-2 border-current border-t-transparent rounded-full"
          ></span>
          <.icon :if={!@starting} name="pi-play" class="h-3.5 w-3.5" />
          {@start_label}
        </button>
        <.link
          :if={@show_no_task}
          navigate={~p"/issues/#{@issue.identifier}"}
          id={"#{@key}-no-task"}
          title="No task in Rail. Open the issue to start one."
          class="relative z-10 shrink-0 inline-flex items-center gap-1.5 h-6 px-2 rounded-full border border-slate-200 dark:border-slate-700 text-xs text-slate-500 dark:text-slate-400 hover:bg-slate-100 dark:hover:bg-slate-700 whitespace-nowrap focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500"
        >
          <.icon name="pi-minus-circle" class="h-3.5 w-3.5 shrink-0" />
          <span>No task</span>
        </.link>
      </div>

      <div class="mt-1 pl-[100px] flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-slate-600 dark:text-slate-300">
        <span
          :if={@open_blockers != []}
          id={"#{@key}-blocked"}
          class="inline-flex items-center gap-1 font-semibold text-red-700 dark:text-red-300"
        >
          <.icon name="pi-prohibit-bold" class="h-3.5 w-3.5 shrink-0" />
          <span>
            Blocked by <span
              :for={{%{issue: blocker}, index} <- Enum.with_index(@open_blockers)}
              phx-no-format
            ><.link
                navigate={~p"/issues/#{blocker.identifier}"}
                id={"#{@key}-blocker-#{blocker.identifier}"}
                title={blocker.title}
                class="relative z-10 font-mono hover:underline rounded focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500"
              >{blocker.identifier}</.link>{if index < length(@open_blockers) - 1, do: ", "}</span>
          </span>
        </span>

        <button
          :if={@show_owner_menu}
          type="button"
          id={"#{@key}-owner"}
          aria-haspopup="menu"
          aria-expanded={to_string(@owner_menu_open)}
          aria-label={"Assignee: #{@owner_name}. Change assignee"}
          phx-click="toggle_menu"
          phx-value-issue_id={@issue.id}
          phx-value-kind="owner"
          phx-target={@myself}
          class={[
            "relative z-10 inline-flex items-center gap-1.5 h-6 -my-1 px-1.5 rounded-md min-w-0 hover:bg-slate-100 dark:hover:bg-slate-800 cursor-pointer focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500",
            @owner_menu_open &&
              "bg-slate-100 dark:bg-slate-800 ring-1 ring-slate-300 dark:ring-slate-600"
          ]}
        >
          <.owner_label user={@issue.owner_user} />
        </button>
        <span
          :if={!@show_owner_menu}
          id={"#{@key}-owner"}
          title={@owner_locked && "Follows the parent task's owner"}
          class="inline-flex items-center gap-1.5 px-1.5 min-w-0"
        >
          <.owner_label user={@issue.owner_user} />
          <.icon
            :if={@owner_locked and @editable}
            name="pi-lock-simple"
            class="h-3 w-3 shrink-0 text-slate-500"
          />
        </span>
        <div
          :if={@owner_menu_open}
          id={"#{@key}-owner-menu"}
          popover="manual"
          phx-hook="StatusMenu"
          phx-mounted={JS.ignore_attributes(["style"])}
          phx-target={@myself}
          data-trigger={"#{@key}-owner"}
          role="menu"
          aria-label={"Assignee of #{@issue.identifier}"}
          class="fixed inset-auto m-0 p-0 w-64 rounded-xl border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 text-slate-900 dark:text-slate-100 shadow-lg"
        >
          <ul role="none" class="max-h-72 overflow-y-auto p-1">
            <li role="none">
              <button
                type="button"
                role="menuitem"
                id={"#{@key}-assign-none"}
                aria-current={!@issue.owner_user_id && "true"}
                phx-click="assign_sub_issue"
                phx-value-issue_id={@issue.id}
                phx-value-user_id=""
                phx-target={@myself}
                class={menu_item_class(!@issue.owner_user_id)}
              >
                <.assignee user={nil} />
                <span class="flex-1 text-left">No assignee</span>
                <.icon :if={!@issue.owner_user_id} name="pi-check" class="h-4 w-4 shrink-0" />
              </button>
            </li>
            <li :for={user <- @assignees} role="none">
              <button
                type="button"
                role="menuitem"
                id={"#{@key}-assign-#{user.id}"}
                aria-current={@issue.owner_user_id == user.id && "true"}
                phx-click="assign_sub_issue"
                phx-value-issue_id={@issue.id}
                phx-value-user_id={user.id}
                phx-target={@myself}
                class={menu_item_class(@issue.owner_user_id == user.id)}
              >
                <.assignee user={user} />
                <span class="flex-1 min-w-0 text-left truncate">{user_name(user)}</span>
                <.icon :if={@issue.owner_user_id == user.id} name="pi-check" class="h-4 w-4 shrink-0" />
              </button>
            </li>
          </ul>
        </div>

        <button
          :if={@editable}
          type="button"
          id={"#{@key}-cycle"}
          aria-haspopup="menu"
          aria-expanded={to_string(@cycle_menu_open)}
          aria-label={"Cycle: #{cycle_text(@cycle)}. Change cycle"}
          phx-click="toggle_menu"
          phx-value-issue_id={@issue.id}
          phx-value-kind="cycle"
          phx-target={@myself}
          class={[
            "relative z-10 inline-flex items-center gap-1.5 h-6 -my-1 px-1.5 rounded-md min-w-0 hover:bg-slate-100 dark:hover:bg-slate-800 cursor-pointer focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500",
            @cycle_menu_open &&
              "bg-slate-100 dark:bg-slate-800 ring-1 ring-slate-300 dark:ring-slate-600"
          ]}
        >
          <.cycle_label cycle={@cycle} />
        </button>
        <span
          :if={!@editable}
          id={"#{@key}-cycle"}
          class="inline-flex items-center gap-1.5 px-1.5 min-w-0"
        >
          <.cycle_label cycle={@cycle} />
        </span>
        <div
          :if={@cycle_menu_open}
          id={"#{@key}-cycle-menu"}
          popover="manual"
          phx-hook="StatusMenu"
          phx-mounted={JS.ignore_attributes(["style"])}
          phx-target={@myself}
          data-trigger={"#{@key}-cycle"}
          role="menu"
          aria-label={"Cycle of #{@issue.identifier}"}
          class="fixed inset-auto m-0 p-0 w-72 rounded-xl border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 text-slate-900 dark:text-slate-100 shadow-lg"
        >
          <ul role="none" class="max-h-72 overflow-y-auto p-1">
            <li role="none">
              <button
                type="button"
                role="menuitem"
                id={"#{@key}-cycle-none"}
                aria-current={!@issue.cycle_id && "true"}
                phx-click="set_sub_issue_cycle"
                phx-value-issue_id={@issue.id}
                phx-value-cycle_id=""
                phx-target={@myself}
                class={menu_item_class(!@issue.cycle_id)}
              >
                <.icon
                  name="pi-minus-circle"
                  class="h-4 w-4 shrink-0 text-slate-500 dark:text-slate-400"
                />
                <span class="flex-1 text-left">No cycle</span>
                <.icon :if={!@issue.cycle_id} name="pi-check" class="h-4 w-4 shrink-0" />
              </button>
            </li>
            <li :for={cycle <- @cycle_options} role="none">
              <button
                type="button"
                role="menuitem"
                id={"#{@key}-cycle-#{cycle.id}"}
                aria-current={@issue.cycle_id == cycle.id && "true"}
                phx-click="set_sub_issue_cycle"
                phx-value-issue_id={@issue.id}
                phx-value-cycle_id={cycle.id}
                phx-target={@myself}
                class={menu_item_class(@issue.cycle_id == cycle.id)}
              >
                <.icon
                  name="pi-arrows-clockwise"
                  class="h-4 w-4 shrink-0 text-slate-500 dark:text-slate-400"
                />
                <span class="flex-1 text-left min-w-0">
                  <span class="block truncate">{cycle_text(cycle)}</span>
                  <span class="block text-xs text-slate-500 dark:text-slate-400">
                    {if cycle.status == :running, do: "Current · "}{cycle_dates(cycle)}
                  </span>
                </span>
                <.icon :if={@issue.cycle_id == cycle.id} name="pi-check" class="h-4 w-4 shrink-0" />
              </button>
            </li>
          </ul>
        </div>
      </div>

      <p
        :if={@error}
        id={"#{@key}-error"}
        role="alert"
        class="relative z-10 mt-1.5 pl-[100px] flex items-start gap-1.5 text-xs text-red-700 dark:text-red-300"
      >
        <.icon name="pi-warning-circle" class="h-3.5 w-3.5 shrink-0 mt-px" />
        <span class="min-w-0 break-words">{@error}</span>
      </p>
    </div>
    """
  end

  attr :user, :any, required: true

  defp owner_label(assigns) do
    ~H"""
    <span class="flex shrink-0 *:h-4 *:w-4 *:text-[8px]"><.assignee user={@user} /></span>
    <span :if={@user} class="truncate">{user_name(@user)}</span>
    <span :if={!@user} class="truncate text-slate-500">Unassigned</span>
    """
  end

  attr :cycle, :any, required: true

  defp cycle_label(assigns) do
    ~H"""
    <.icon name="pi-arrows-clockwise" class="h-3.5 w-3.5 shrink-0 text-slate-400" />
    <span :if={@cycle} class="truncate">{cycle_text(@cycle)}</span>
    <span :if={@cycle} class="text-slate-500 whitespace-nowrap">{cycle_dates(@cycle)}</span>
    <span :if={!@cycle} class="text-slate-500">No cycle</span>
    """
  end

  defp child(socket, issue_id), do: Enum.find(socket.assigns.children, &(&1.id == issue_id))

  defp open_menu({issue_id, kind}, issue_id), do: kind
  defp open_menu(_another_row_or_none, _issue_id), do: nil

  defp error_text({:start, text, _task_id}), do: text
  defp error_text({:write, text}), do: text
  defp error_text(nil), do: nil

  defp forget_shown(socket) do
    socket
    |> assign(:children, [])
    |> assign(:fingerprint, nil)
    |> assign(:blockers, %{})
    |> assign(:cycles, nil)
    |> assign(:starting, MapSet.new())
    |> assign(:errors, %{})
    |> assign(:open_menu, nil)
  end

  defp settle(socket, issue_id, {:ok, _issue}, _error),
    do: socket |> assign(:open_menu, nil) |> update(:errors, &Map.delete(&1, issue_id)) |> load_children()

  defp settle(socket, issue_id, {:error, reason}, error) do
    socket
    |> assign(:open_menu, nil)
    |> update(:errors, &Map.put(&1, issue_id, {:write, error.(reason)}))
    |> load_children()
  end

  defp load_children(%{assigns: %{issue: %Issue{id: id}}} = socket) do
    children =
      case Issues.get_issue(id, preload: [children: @child_preload]) do
        {:ok, %Issue{} = fresh} -> Issue.calculate_children(fresh)
        {:error, :not_found} -> []
      end

    task_ids = Map.new(children, &{&1.id, &1.task && &1.task.id})

    errors =
      Map.filter(socket.assigns.errors, fn
        {child_id, {:start, _text, task_id}} -> Map.fetch(task_ids, child_id) == {:ok, task_id}
        {child_id, {:write, _text}} -> Map.has_key?(task_ids, child_id)
      end)

    socket |> assign(:children, children) |> assign(:errors, errors)
  end

  defp read_blockers(%{assigns: %{children: []}} = socket), do: assign(socket, :blockers, %{})

  defp read_blockers(%{assigns: %{children: children}} = socket),
    do: start_async(socket, :blockers, fn -> Issues.get_blockers(children) end)

  defp read_cycles(%{assigns: %{issue: %Issue{project: project}}} = socket) do
    {:ok, %{cycles: cycles}} = Issues.get_cycles(project)
    assign(socket, :cycles, cycles)
  end

  defp menu_item_class(current) do
    [
      "w-full flex items-center gap-2.5 px-2 py-1.5 rounded-lg text-sm text-left cursor-pointer hover:bg-slate-100 dark:hover:bg-slate-800 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500",
      current && "bg-slate-100 dark:bg-slate-800"
    ]
  end

  defp user_name(user), do: user.name || user.login

  defp cycle_text(nil), do: "No cycle"
  defp cycle_text(cycle), do: cycle.name || "Cycle #{cycle.number}"

  defp cycle_dates(cycle),
    do: "#{Calendar.strftime(cycle.starts_on, "%b %-d")} – #{Calendar.strftime(cycle.ends_on, "%b %-d")}"

  defp assign_error(:split_child), do: "Its owner follows the parent task's owner, so it cannot be changed here."
  defp assign_error(:not_assignable), do: "That person cannot be assigned to this issue."
  defp assign_error(:not_found), do: "It is no longer in this project, so its assignee was not changed."
  defp assign_error(%Ecto.Changeset{}), do: "Could not change the assignee."

  defp cycle_error(:not_found), do: "That cycle has ended or no longer exists."
  defp cycle_error(%Ecto.Changeset{}), do: "Could not change the cycle."
end
