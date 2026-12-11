defmodule RailWeb.SandboxesLive do
  @moduledoc false
  use RailWeb, :live_view

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Scope
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users.Schemas.User

  on_mount {RailWeb.UserAuth, {:require_tab, :sandboxes}}

  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Rail.PubSub, "sandboxes")

    socket =
      socket
      |> assign(:page_title, "Sandboxes")
      |> assign(:current_section, :sandboxes)
      |> load_sandboxes()

    {:ok, socket}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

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
      <div id="sandboxes-view" data-qa="sandboxes-view" class="space-y-6">
        <div>
          <h1 class="text-2xl font-bold tracking-tight text-slate-900 dark:text-slate-100">
            Sandboxes
          </h1>
          <p id="sandboxes-intro" class="mt-1 text-sm text-slate-500 dark:text-slate-400">
            Every agent turn, setup and CI command runs in its task's pod in Rail's cluster, which asks for what the command that started it needs.
          </p>
        </div>

        <section>
          <h2
            id="waiting-sandboxes-title"
            class="mb-3 text-xs font-medium uppercase tracking-[0.14em] text-slate-500 dark:text-slate-400"
          >
            Held · oldest first
          </h2>
          <div class="rounded-xl border border-slate-200 dark:border-slate-700/70 overflow-x-auto">
            <table id="waiting-sandboxes" class="w-full">
              <thead class="bg-slate-50 dark:bg-slate-800/40">
                <tr>
                  <.th>Task</.th>
                  <.th>Role</.th>
                  <.th>For</.th>
                  <.th>Asks for</.th>
                  <.th>Waiting</.th>
                  <.th />
                </tr>
              </thead>
              <tbody>
                <tr :if={@waiting_rows == []}>
                  <td colspan="6" class="px-4 py-4 text-sm text-slate-500 dark:text-slate-400">
                    Nothing is held. A turn waits here only while its account is signed out.
                  </td>
                </tr>
                <tr
                  :for={sandbox <- @waiting_rows}
                  id={"waiting-#{sandbox.id}"}
                  class="border-t border-slate-200 dark:border-slate-700/70"
                >
                  <td class="px-4 py-2.5"><.task_cell sandbox={sandbox} /></td>
                  <td class="whitespace-nowrap px-4 py-2.5 text-sm text-slate-800 dark:text-slate-200">
                    {sandbox.run.role.name}
                  </td>
                  <td
                    data-qa="for"
                    class="whitespace-nowrap px-4 py-2.5 text-xs text-slate-500 dark:text-slate-400"
                  >
                    {sandbox_for(sandbox)}
                  </td>
                  <td
                    data-qa="needs"
                    class="whitespace-nowrap px-4 py-2.5 font-mono text-xs text-slate-700 dark:text-slate-300"
                  >
                    {requests(sandbox)}
                  </td>
                  <td class="whitespace-nowrap px-4 py-2.5 font-mono text-xs text-slate-500 dark:text-slate-400">
                    <span
                      id={"waiting-for-#{sandbox.id}"}
                      phx-hook="Elapsed"
                      data-started-at={DateTime.to_iso8601(sandbox.queued_at)}
                      data-elapsed-seconds="0"
                    >
                      {format_duration(DateTime.diff(@now, sandbox.queued_at))}
                    </span>
                  </td>
                  <td class="whitespace-nowrap px-4 py-2.5 text-right">
                    <.stop_button run_id={sandbox.run_id} />
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>

        <section>
          <h2
            id="running-sandboxes-title"
            class="mb-3 text-xs font-medium uppercase tracking-[0.14em] text-slate-500 dark:text-slate-400"
          >
            Running · {length(@running)}
          </h2>
          <div class="rounded-xl border border-slate-200 dark:border-slate-700/70 overflow-x-auto">
            <table id="running-sandboxes" class="w-full">
              <thead class="bg-slate-50 dark:bg-slate-800/40">
                <tr>
                  <.th>Task</.th>
                  <.th>Role</.th>
                  <.th>For</.th>
                  <.th>Asks for</.th>
                  <.th>Pod</.th>
                  <.th>Running</.th>
                  <.th />
                </tr>
              </thead>
              <tbody>
                <tr :if={@running == []}>
                  <td colspan="7" class="px-4 py-4 text-sm text-slate-500 dark:text-slate-400">
                    No sandbox is running.
                  </td>
                </tr>
                <tr
                  :for={sandbox <- @running}
                  id={"running-#{sandbox.id}"}
                  class="border-t border-slate-200 dark:border-slate-700/70"
                >
                  <td class="px-4 py-2.5"><.task_cell sandbox={sandbox} /></td>
                  <td class="whitespace-nowrap px-4 py-2.5 text-sm text-slate-800 dark:text-slate-200">
                    {sandbox.run.role.name}
                  </td>
                  <td
                    data-qa="for"
                    class="whitespace-nowrap px-4 py-2.5 text-xs text-slate-500 dark:text-slate-400"
                  >
                    {sandbox_for(sandbox)}
                  </td>
                  <td
                    data-qa="requests"
                    class="whitespace-nowrap px-4 py-2.5 font-mono text-xs text-slate-700 dark:text-slate-300"
                  >
                    {requests(sandbox)}
                  </td>
                  <td
                    data-qa="pod"
                    class="px-4 py-2.5 text-xs text-slate-500 dark:text-slate-400 max-w-[20rem] truncate"
                    title={pod(sandbox)}
                  >
                    {pod(sandbox)}
                  </td>
                  <td
                    data-qa="running-for"
                    class="whitespace-nowrap px-4 py-2.5 font-mono text-xs text-slate-500 dark:text-slate-400"
                  >
                    {format_age(DateTime.diff(@now, sandbox.started_at))}
                  </td>
                  <td class="whitespace-nowrap px-4 py-2.5 text-right">
                    <.stop_button run_id={sandbox.run_id} />
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>

        <section>
          <h2 class="mb-3 text-xs font-medium uppercase tracking-[0.14em] text-slate-500 dark:text-slate-400">
            Ended · last hour
          </h2>
          <div class="rounded-xl border border-slate-200 dark:border-slate-700/70 overflow-x-auto">
            <table id="ended-sandboxes" class="w-full">
              <thead class="bg-slate-50 dark:bg-slate-800/40">
                <tr>
                  <.th>Task</.th>
                  <.th>Role</.th>
                  <.th>For</.th>
                  <.th>How it ended</.th>
                  <.th>Ended</.th>
                </tr>
              </thead>
              <tbody>
                <tr :if={@ended == []}>
                  <td colspan="5" class="px-4 py-4 text-sm text-slate-500 dark:text-slate-400">
                    No sandbox ended in the last hour.
                  </td>
                </tr>
                <tr
                  :for={sandbox <- @ended}
                  id={"ended-#{sandbox.id}"}
                  class="border-t border-slate-200 dark:border-slate-700/70"
                >
                  <% ending = ending(sandbox) %>
                  <td class="px-4 py-2.5"><.task_cell sandbox={sandbox} /></td>
                  <td class="whitespace-nowrap px-4 py-2.5 text-sm text-slate-800 dark:text-slate-200">
                    {sandbox.run.role.name}
                  </td>
                  <td
                    data-qa="for"
                    class="whitespace-nowrap px-4 py-2.5 text-xs text-slate-500 dark:text-slate-400"
                  >
                    {sandbox_for(sandbox)}
                  </td>
                  <td class="whitespace-nowrap px-4 py-2.5">
                    <span
                      data-qa="ended-how"
                      class={["inline-flex items-center gap-1.5 text-xs font-semibold", ending.class]}
                    >
                      <.icon name={ending.icon} class="size-3.5" />{ending.label}
                    </span>
                  </td>
                  <td class="whitespace-nowrap px-4 py-2.5 font-mono text-xs text-slate-500 dark:text-slate-400">
                    <.clock id={"ended-at-#{sandbox.id}"} at={sandbox.ended_at} />
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <p class="mt-2 text-xs text-slate-500 dark:text-slate-400">
            Whatever a command ends with, its run settles with everything it wrote. A task's pod stops once it has run nothing for a few minutes, and keeps its disk.
          </p>
        </section>
      </div>
    </Layouts.app>
    """
  end

  def handle_event("stop", _params, %{assigns: %{current_scope: %Scope{user: %User{github_id: nil}}}} = socket) do
    socket = put_flash(socket, :error, "Connect GitHub in Connected accounts before you stop a run.")
    {:noreply, socket}
  end

  def handle_event("stop", %{"run_id" => run_id}, socket) do
    %{waiting_rows: waiting_rows, running: running} = socket.assigns

    if Enum.any?(waiting_rows ++ running, &(&1.run_id == run_id)) do
      {:ok, run} = Pipeline.get_run(run_id)
      {:ok, _stopped, _queued} = Pipeline.stop_run(socket.assigns.current_scope, run)
    end

    {:noreply, load_sandboxes(socket)}
  end

  def handle_info(:sandboxes_changed, socket), do: {:noreply, load_sandboxes(socket)}
  attr :sandbox, OsProcess, required: true

  defp task_cell(assigns) do
    ~H"""
    <.link
      navigate={~p"/tasks/#{@sandbox.task_id}"}
      class="flex items-center gap-2 min-w-0 hover:underline"
    >
      <span class="font-mono text-xs text-slate-500 dark:text-slate-400 w-20 shrink-0 truncate">
        {@sandbox.run.task.issue.identifier}
      </span>
      <span class="truncate text-sm text-slate-800 dark:text-slate-200 max-w-[24rem]">
        {@sandbox.run.task.issue.title}
      </span>
    </.link>
    """
  end

  attr :run_id, :string, required: true

  defp stop_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="stop"
      phx-value-run_id={@run_id}
      class="inline-flex items-center gap-1 px-2 py-1 rounded-md text-xs font-semibold text-slate-500 dark:text-slate-400 hover:bg-red-500/10 hover:text-red-600 dark:hover:text-red-400 cursor-pointer"
    >
      <.icon name="pi-stop-fill" class="size-3" />Stop
    </button>
    """
  end

  slot :inner_block

  defp th(assigns) do
    ~H"""
    <th class="whitespace-nowrap px-4 py-2.5 text-left text-[11px] font-medium uppercase tracking-[0.14em] text-slate-500 dark:text-slate-400">
      {render_slot(@inner_block)}
    </th>
    """
  end

  attr :id, :string, required: true
  attr :at, DateTime, required: true

  defp clock(assigns) do
    ~H"""
    <span id={@id} phx-hook="LocalTime" data-at={DateTime.to_iso8601(@at)}>{Calendar.strftime(
      @at,
      "%H:%M"
    )}</span>
    """
  end

  defp load_sandboxes(socket) do
    now = DateTime.utc_now()
    preload = [:stopped_by, :sandbox, run: [:role, os_processes: OsProcess.without_launch(), task: :issue]]

    waiting = Tools.list_os_processes(status: [:waiting_for_resources], order: :queue, preload: preload)

    running =
      [status: [:starting, :running], sandboxed: true, preload: preload]
      |> Tools.list_os_processes()
      |> Enum.sort_by(& &1.started_at, DateTime)

    ended = Tools.list_os_processes(ended_after: DateTime.shift(now, hour: -1), sandboxed: true, preload: preload)

    visible? = fn
      %OsProcess{id: id, run: %{os_processes: turns, task: %{project_id: project_id, issue: %{}}}} ->
        Enum.any?(turns, &(&1.id == id)) and Scope.can_access_project?(socket.assigns.current_scope, project_id)

      %OsProcess{} ->
        false
    end

    socket
    |> assign(:now, now)
    |> assign(:waiting_rows, Enum.filter(waiting, visible?))
    |> assign(:running, Enum.filter(running, visible?))
    |> assign(:ended, Enum.filter(ended, visible?))
  end

  defp sandbox_for(%OsProcess{kind: :setup}), do: "Setup"
  defp sandbox_for(%OsProcess{kind: :ci, platform: :web}), do: "CI"
  defp sandbox_for(%OsProcess{kind: :ci, platform: platform}), do: "CI · #{platform_label(platform)}"
  defp sandbox_for(%OsProcess{kind: :check, platform: platform}), do: "Platform check · #{platform_label(platform)}"

  defp sandbox_for(%OsProcess{kind: :agent, run: %Run{os_processes: os_processes}} = sandbox) do
    turn =
      os_processes
      |> Enum.filter(&(&1.kind == :agent))
      |> Enum.sort_by(& &1.id)
      |> Enum.sort_by(& &1.inserted_at, DateTime)
      |> Enum.find_index(&(&1.id == sandbox.id))

    "Turn #{turn + 1}"
  end

  defp platform_label(:web), do: "web"
  defp platform_label(:ios), do: "iOS"
  defp platform_label(:android), do: "Android"

  defp requests(%OsProcess{reserved_cpus: cpus, reserved_memory_gb: memory}) do
    [cpus && format_reservation(%{reserved_cpus: cpus}), memory && "#{memory} GB"]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp pod(%OsProcess{sandbox: %{status: :starting, note: note}}) when is_binary(note), do: "Waiting: #{note}"
  defp pod(%OsProcess{sandbox: %{status: :starting}}), do: "Starting"
  defp pod(%OsProcess{sandbox: %{status: :running, container_id: name}}), do: name
  defp pod(%OsProcess{}), do: "—"

  @finished "text-emerald-600 dark:text-emerald-400"
  @failed "text-red-600 dark:text-red-400"
  @stopped "text-slate-600 dark:text-slate-300"

  defp ending(%OsProcess{ended_reason: reason}) when reason in [:finished, :handed_over],
    do: %{label: "Finished", icon: "pi-check-circle", class: @finished}

  defp ending(%OsProcess{ended_reason: :out_of_memory}),
    do: %{label: "Killed · its node ran out of memory", icon: "pi-x-circle", class: @failed}

  defp ending(%OsProcess{ended_reason: :sandbox_lost}),
    do: %{label: "Lost its sandbox", icon: "pi-warning", class: @failed}

  defp ending(%OsProcess{ended_reason: :killed}), do: %{label: "Killed", icon: "pi-x-circle", class: @failed}
  defp ending(%OsProcess{ended_reason: :timed_out}), do: %{label: "Timed out", icon: "pi-clock", class: @failed}

  defp ending(%OsProcess{ended_reason: :failed_to_start}),
    do: %{label: "Could not start", icon: "pi-warning-circle", class: @failed}

  defp ending(%OsProcess{ended_reason: :stopped, stopped_by: %{name: name}}) when is_binary(name),
    do: %{label: "Stopped by #{name}", icon: "pi-pause-circle", class: @stopped}

  defp ending(%OsProcess{}), do: %{label: "Stopped", icon: "pi-pause-circle", class: @stopped}
end
