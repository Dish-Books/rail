defmodule RailWeb.Settings.HostsLive do
  @moduledoc false
  use RailWeb, :live_view

  alias Rail.Tools
  alias Rail.Tools.Schemas.SandboxHost
  alias Rail.Tools.Schemas.SandboxHostK8s

  @setup_url "https://github.com/Dish-Books/rail/blob/main/docs/sandbox-hosts.md"
  @k8s_setup_url "https://github.com/Dish-Books/rail/blob/main/docs/k8s-host.md"
  @platforms [web: {"pi-globe", "Web"}, ios: {"pi-apple-logo", "iOS"}, android: {"pi-android-logo", "Android"}]
  @engines %{mac: "Mac, run by rail-host", k8s: "k8s, run through its API"}

  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Rail.PubSub, "sandbox_hosts")
      Phoenix.PubSub.subscribe(Rail.PubSub, "sandboxes")
    end

    socket =
      socket
      |> assign(:page_title, "Hosts")
      |> assign(:current_section, :hosts)
      |> assign(:statuses, nil)
      |> assign(:sheet, nil)
      |> assign(:sheet_host_id, nil)
      |> assign(:changeset, nil)
      |> assign(:token, nil)
      |> assign(:modal, nil)
      |> assign(:error_message, nil)
      |> assign(:image, Rail.sandbox_image())
      |> assign(:runtime, Rail.sandbox_runtime())
      |> assign_sheet_status()
      |> start_async(:statuses, &Tools.list_sandbox_hosts/0)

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
      <div class={[@sheet && "2xl:pr-[440px]"]}>
        <div class="max-w-[90rem] mx-auto py-10 px-4 sm:px-6 lg:px-8 space-y-10" id="hosts-settings">
          <div>
            <h1 class="text-2xl font-bold tracking-tight text-slate-900 dark:text-slate-100">
              Hosts
            </h1>
            <p class="mt-1 text-sm text-slate-500 dark:text-slate-400">
              Machines Rail starts sandboxes on, and the platforms each offers.
            </p>
          </div>

          <.settings_nav current_scope={@current_scope} active_tab={:hosts} />

          <div
            :if={@error_message}
            id="hosts-error-banner"
            class="rounded-md bg-red-50 p-4 border border-red-200 text-sm text-red-700 flex items-center justify-between"
          >
            <span id="hosts-error-text">{@error_message}</span>
            <button
              type="button"
              phx-click="clear_error"
              id="clear-hosts-error-button"
              class="text-red-500 hover:text-red-700 font-bold"
            >
              ✕
            </button>
          </div>

          <section id="hosts-section">
            <div class="mb-3 flex items-end justify-between gap-4">
              <h2
                id="hosts-count"
                class="text-xs font-medium uppercase tracking-[0.14em] text-slate-500 dark:text-slate-400"
              >
                Hosts<span :if={@statuses}> · {length(@statuses)}</span>
              </h2>
              <.button size="sm" variant="primary" id="add-host-button" phx-click="open_add">
                <.icon name="pi-plus" class="h-3.5 w-3.5" /> Add host
              </.button>
            </div>
            <%!-- Seven columns need more than an iPad in portrait gives them, so the table scrolls inside its frame. --%>
            <div class="rounded-xl border border-slate-200 dark:border-slate-700/70 overflow-x-auto bg-slate-50 dark:bg-slate-800/40">
              <table class="w-full min-w-[56rem] table-fixed" id="hosts-list">
                <colgroup>
                  <col class="w-[22%]" />
                  <col class="w-36" />
                  <col class="w-28" />
                  <col class="w-28" />
                  <col class="w-[18%]" />
                  <col />
                  <col class="w-12" />
                </colgroup>
                <thead class="bg-slate-50 dark:bg-slate-800/60">
                  <tr>
                    <.th>Host</.th>
                    <.th>Platforms</.th>
                    <.th>CPUs</.th>
                    <.th>Memory</.th>
                    <.th>Image</.th>
                    <.th>Status</.th>
                    <th></th>
                  </tr>
                </thead>
                <tbody>
                  <tr
                    :if={!@statuses}
                    id="hosts-loading"
                    class="border-t border-slate-200 dark:border-slate-700/70"
                  >
                    <td colspan="7" class="px-4 py-3 text-sm text-slate-500 dark:text-slate-400">
                      Reading the hosts…
                    </td>
                  </tr>
                  <.host_row
                    :for={status <- @statuses || []}
                    status={status}
                    image={@image}
                    runtime={@runtime}
                    selected={
                      @sheet == :host and status.host != nil and status.host.id == @sheet_host_id
                    }
                  />
                </tbody>
              </table>
            </div>
            <p id="hosts-note" class="mt-2 text-xs text-slate-500 dark:text-slate-400">
              CPUs and memory are what sandboxes may use there, with what running commands reserve now. A command goes to its task's sandbox's host, or else to the first host online that offers its platform and has room.
            </p>
          </section>
        </div>
      </div>

      <.side_sheet :if={@sheet == :add} id="add-host-sheet" label="Add host" on_close="close_sheet">
        <:header>
          <p class="py-1 text-base font-semibold text-slate-900 dark:text-slate-100">Add host</p>
        </:header>

        <.form
          for={@changeset}
          id="add-host-form"
          phx-change="validate"
          phx-submit="save"
          class="space-y-5"
        >
          <div>
            <.input
              type="select"
              label="Engine"
              name="sandbox_host[engine]"
              id="host-engine-input"
              value={Ecto.Changeset.get_field(@changeset, :engine)}
              options={[{"Mac, run by rail-host", "mac"}, {"k8s, run through its API", "k8s"}]}
            />
            <p
              :if={Ecto.Changeset.get_field(@changeset, :engine) != :k8s}
              class="mt-1.5 text-xs text-slate-500 dark:text-slate-400"
            >
              rail-host runs each task as a macOS user of its own, with no VM. Docker is Rail's own host only.
            </p>
            <p
              :if={Ecto.Changeset.get_field(@changeset, :engine) == :k8s}
              id="host-engine-k8s-note"
              class="mt-1.5 text-xs text-slate-500 dark:text-slate-400"
            >
              Each task runs as a pod in the cluster's namespace, on disks of its own, through the kubeconfig Rail reads from RAIL_KUBECONFIG.
            </p>
          </div>
          <.host_fields changeset={@changeset} placeholders={true} />
          <.button
            type="submit"
            variant="primary"
            id="save-new-host-button"
            phx-disable-with="Adding…"
            class="w-full"
          >
            <.icon name="pi-plus" class="h-3.5 w-3.5" /> Add host
          </.button>
          <p class="text-xs text-slate-500 dark:text-slate-400">
            {if Ecto.Changeset.get_field(@changeset, :engine) == :k8s,
              do: "Rail drives the cluster through its API, so the host needs no token.",
              else: "Rail makes the host a token for its control socket and shows it next, once."}
            <.setup_link
              id="add-host-setup-link"
              k8s={Ecto.Changeset.get_field(@changeset, :engine) == :k8s}
            />
          </p>
        </.form>
      </.side_sheet>

      <.side_sheet
        :if={@sheet == :host and @sheet_status != nil}
        id="host-sheet"
        label={@sheet_status.host.name}
        on_close="close_sheet"
      >
        <:header>
          <p
            class="text-base font-semibold text-slate-900 dark:text-slate-100 truncate"
            title={@sheet_status.host.name}
          >
            {@sheet_status.host.name}
          </p>
          <p class="mt-0.5 text-xs text-slate-500 dark:text-slate-400">
            {engine_label(@sheet_status.host)}
          </p>
          <div class="mt-1"><.status_line id="host-sheet-status" status={@sheet_status} /></div>
        </:header>

        <div
          :if={@token}
          id="host-sheet-token"
          class="rounded-lg border border-indigo-200 dark:border-indigo-400/30 bg-indigo-50 dark:bg-indigo-400/10 p-4 space-y-2"
        >
          <p class="text-sm font-medium text-slate-900 dark:text-slate-100">Control token</p>
          <p class="text-xs text-slate-600 dark:text-slate-300">
            Put it in rail-host's config on {@sheet_status.host.name}. Rail keeps only its hash, so this is the one time it is shown.
          </p>
          <p
            id="host-sheet-token-value"
            class="rounded-md bg-white dark:bg-slate-950/60 px-3 py-2 font-mono text-[12px] text-slate-800 dark:text-slate-200 break-all"
          >
            {@token}
          </p>
          <button
            type="button"
            id="copy-host-token"
            phx-hook="CopyText"
            data-copy-text={@token}
            class="group inline-flex items-center gap-1 text-xs font-medium text-indigo-600 dark:text-indigo-300 hover:underline rounded cursor-pointer focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-indigo-500"
          >
            <.icon name="pi-copy" class="size-3.5" />
            <span class="group-data-[copied]:hidden">Copy token</span>
            <span class="hidden group-data-[copied]:inline">Copied</span>
          </button>
        </div>

        <dl id="host-sheet-figures" class="text-xs divide-y divide-slate-200 dark:divide-slate-700/70">
          <div class="flex justify-between gap-4 py-1.5">
            <dt class="text-slate-500 dark:text-slate-400">CPUs</dt>
            <dd class="font-mono text-slate-800 dark:text-slate-200 text-right">
              <.share
                id="host-sheet-cpus"
                share={@sheet_status.reserved_cpus}
                total={@sheet_status.cpus}
              />
            </dd>
          </div>
          <div class="flex justify-between gap-4 py-1.5">
            <dt class="text-slate-500 dark:text-slate-400">Memory</dt>
            <dd class="font-mono text-slate-800 dark:text-slate-200 text-right">
              {memory(@sheet_status.memory_gb)}
            </dd>
          </div>
          <div class="flex justify-between gap-4 py-1.5">
            <dt class="text-slate-500 dark:text-slate-400">Sandboxes</dt>
            <dd id="host-sheet-slots" class="font-mono text-slate-800 dark:text-slate-200 text-right">
              {slots(@sheet_status)}
            </dd>
          </div>
          <div
            :if={@sheet_status.host.reported["nodes"]}
            class="flex justify-between gap-4 py-1.5"
          >
            <dt class="text-slate-500 dark:text-slate-400">Nodes</dt>
            <dd id="host-sheet-nodes" class="font-mono text-slate-800 dark:text-slate-200 text-right">
              {@sheet_status.host.reported["nodes"]}
            </dd>
          </div>
          <div :if={@sheet_status.host.reported["version"]} class="flex justify-between gap-4 py-1.5">
            <dt class="text-slate-500 dark:text-slate-400">
              {if @sheet_status.host.engine == :k8s, do: "Kubernetes", else: "rail-host"}
            </dt>
            <dd
              id="host-sheet-version"
              class="font-mono text-slate-800 dark:text-slate-200 text-right"
            >
              {@sheet_status.host.reported["version"]}
            </dd>
          </div>
          <div :if={@sheet_status.host.address} class="flex justify-between gap-4 py-1.5">
            <dt class="text-slate-500 dark:text-slate-400">Last address</dt>
            <dd
              id="host-sheet-address"
              class="font-mono text-slate-800 dark:text-slate-200 text-right"
            >
              {@sheet_status.host.address}
            </dd>
          </div>
        </dl>

        <.form
          for={@changeset}
          id="edit-host-form"
          phx-change="validate"
          phx-submit="save"
          class="space-y-5 border-t border-slate-200 dark:border-slate-700 pt-5"
        >
          <.host_fields changeset={@changeset} placeholders={false} />

          <div class="flex items-center justify-between gap-3">
            <.button
              type="submit"
              variant="primary"
              id="save-host-button"
              phx-disable-with="Saving…"
            >
              Save
            </.button>
            <div class="flex items-center gap-1">
              <.button
                :if={SandboxHost.control_socket?(@sheet_status.host)}
                variant="ghost"
                id="new-token-button"
                phx-click="confirm_token"
              >
                <.icon name="pi-key" class="h-3.5 w-3.5" /> New token
              </.button>
              <.button variant="ghost_danger" id="remove-host-button" phx-click="confirm_remove">
                <.icon name="pi-trash" class="h-3.5 w-3.5" /> Remove
              </.button>
            </div>
          </div>
        </.form>
        <.setup_link id="host-sheet-setup-link" k8s={@sheet_status.host.engine == :k8s} />
      </.side_sheet>
    </Layouts.app>

    <div
      :if={@modal != nil and @sheet_status != nil}
      class="fixed inset-0 z-50 flex items-center justify-center bg-zinc-900/50 p-4"
      id="host-modal"
    >
      <div
        class="w-full max-w-md rounded-lg bg-slate-50 dark:bg-slate-800 p-6 shadow-xl space-y-4"
        role="dialog"
        aria-modal="true"
        aria-labelledby="host-modal-title"
      >
        <h2
          id="host-modal-title"
          class="text-base font-semibold text-slate-900 dark:text-slate-100 break-words"
        >
          {modal_title(@modal, @sheet_status.host)}
        </h2>
        <p id="host-modal-body" class="text-sm text-slate-500 dark:text-slate-400 break-words">
          {modal_body(@modal, @sheet_status.host)}
        </p>
        <div class="flex items-center justify-end space-x-3 pt-4 border-t border-slate-200 dark:border-slate-700">
          <.button phx-click="close_modal" id="cancel-host-modal-button" phx-mounted={JS.focus()}>
            Cancel
          </.button>
          <.button
            variant={if @modal == :remove, do: "danger_solid", else: "primary"}
            phx-click={Atom.to_string(@modal)}
            id="confirm-host-modal-button"
            phx-disable-with="Working…"
          >
            {modal_title(@modal, nil)}
          </.button>
        </div>
      </div>
    </div>
    """
  end

  def handle_event("open_add", _params, socket) do
    socket =
      socket
      |> assign(:sheet, :add)
      |> assign(:sheet_host_id, nil)
      |> assign(:token, nil)
      |> assign(:changeset, SandboxHost.create_changeset(%SandboxHost{platforms: [:web, :ios, :android]}, %{}))
      |> assign_sheet_status()

    {:noreply, socket}
  end

  def handle_event("open_host", %{"host_id" => host_id}, socket) do
    socket =
      case Enum.find(socket.assigns.statuses || [], &(&1.host && &1.host.id == host_id)) do
        %{host: host} ->
          socket
          |> assign(:sheet, :host)
          |> assign(:sheet_host_id, host.id)
          |> assign(:token, nil)
          |> assign(:changeset, SandboxHost.changeset(host, %{}))
          |> assign_sheet_status()

        nil ->
          socket
      end

    {:noreply, socket}
  end

  # Escape reaches the sheet too, so with a modal open it only closes the modal.
  def handle_event("close_sheet", _params, %{assigns: %{modal: modal}} = socket) when modal != nil do
    {:noreply, assign(socket, :modal, nil)}
  end

  def handle_event("close_sheet", _params, socket) do
    socket =
      socket
      |> assign(:sheet, nil)
      |> assign(:sheet_host_id, nil)
      |> assign(:changeset, nil)
      |> assign(:token, nil)
      |> assign_sheet_status()

    {:noreply, socket}
  end

  def handle_event("validate", %{"sandbox_host" => params}, %{assigns: %{sheet: :add}} = socket) do
    changeset = %SandboxHost{} |> SandboxHost.create_changeset(params) |> Map.put(:action, :validate)
    {:noreply, assign(socket, :changeset, changeset)}
  end

  def handle_event("validate", %{"sandbox_host" => params}, socket) do
    changeset = socket.assigns.changeset.data |> SandboxHost.changeset(params) |> Map.put(:action, :validate)
    {:noreply, assign(socket, :changeset, changeset)}
  end

  def handle_event("save", %{"sandbox_host" => params}, %{assigns: %{sheet: :add}} = socket) do
    case Tools.create_sandbox_host(socket.assigns.current_scope, params) do
      {:ok, %{host: host, token: token}} ->
        socket =
          socket
          |> assign(:sheet, :host)
          |> assign(:sheet_host_id, host.id)
          |> assign(:token, token)
          |> assign(:changeset, SandboxHost.changeset(host, %{}))
          |> reload_statuses()

        {:noreply, socket}

      {:error, reason} ->
        {:noreply, refused(socket, reason)}
    end
  end

  def handle_event("save", %{"sandbox_host" => params}, %{assigns: %{sheet: :host, sheet_status: %{host: host}}} = socket) do
    case Tools.update_sandbox_host(socket.assigns.current_scope, host, params) do
      {:ok, updated} ->
        socket =
          socket
          |> assign(:changeset, SandboxHost.changeset(updated, %{}))
          |> reload_statuses()

        {:noreply, socket}

      {:error, reason} ->
        {:noreply, refused(socket, reason)}
    end
  end

  def handle_event("confirm_remove", _params, socket), do: {:noreply, assign(socket, :modal, :remove)}
  def handle_event("confirm_token", _params, socket), do: {:noreply, assign(socket, :modal, :token)}

  def handle_event("remove", _params, %{assigns: %{modal: :remove, sheet_status: %{host: host}}} = socket) do
    case Tools.remove_sandbox_host(socket.assigns.current_scope, host) do
      {:ok, _removed} ->
        socket =
          socket
          |> assign(:modal, nil)
          |> assign(:sheet, nil)
          |> assign(:sheet_host_id, nil)
          |> assign(:changeset, nil)
          |> assign(:token, nil)
          |> reload_statuses()

        {:noreply, socket}

      {:error, reason} ->
        socket = socket |> assign(:modal, nil) |> refused(reason)
        {:noreply, socket}
    end
  end

  def handle_event("token", _params, %{assigns: %{modal: :token, sheet_status: %{host: host}}} = socket) do
    case Tools.reset_sandbox_host_token(socket.assigns.current_scope, host) do
      {:ok, %{token: token}} ->
        socket = socket |> assign(:modal, nil) |> assign(:token, token) |> reload_statuses()
        {:noreply, socket}

      {:error, reason} ->
        socket = socket |> assign(:modal, nil) |> refused(reason)
        {:noreply, socket}
    end
  end

  # A confirm that lands after its modal or sheet closed, from a second click or another tab.
  def handle_event(event, _params, socket) when event in ["remove", "token", "save"], do: {:noreply, socket}

  def handle_event("close_modal", _params, socket), do: {:noreply, assign(socket, :modal, nil)}

  def handle_event("clear_error", _params, socket), do: {:noreply, assign(socket, :error_message, nil)}

  def handle_info({:sandbox_host_changed, _host_id}, socket) do
    {:noreply, start_async(socket, :statuses, &Tools.list_sandbox_hosts/0)}
  end

  def handle_info(:sandboxes_changed, socket) do
    {:noreply, start_async(socket, :statuses, &Tools.list_sandbox_hosts/0)}
  end

  def handle_async(:statuses, {:ok, statuses}, socket) do
    socket = socket |> assign(:statuses, statuses) |> assign_sheet_status()
    {:noreply, socket}
  end

  attr :status, :map, required: true
  attr :image, :string, required: true
  attr :runtime, :atom, required: true
  attr :selected, :boolean, required: true

  defp host_row(%{status: %{host: nil}} = assigns) do
    ~H"""
    <tr id="host-row-rail" class="border-t border-slate-200 dark:border-slate-700/70">
      <td class="px-4 py-3 max-w-0">
        <p class="text-sm font-medium text-slate-900 dark:text-slate-100 truncate">Rail's host</p>
        <p class="text-xs text-slate-500 dark:text-slate-400 truncate">{rail_engine(@runtime)}</p>
      </td>
      <td class="px-4 py-3"><.platforms id="host-platforms-rail" platforms={@status.platforms} /></td>
      <td class="px-4 py-3">
        <.share id="host-cpus-rail" share={@status.reserved_cpus} total={@status.cpus} />
      </td>
      <td class="px-4 py-3">
        <span id="host-memory-rail" class="font-mono text-xs text-slate-700 dark:text-slate-300">
          {memory(@status.memory_gb)}
        </span>
      </td>
      <td class="px-4 py-3 max-w-0">
        <p
          id="host-image-rail"
          class="font-mono text-xs text-slate-600 dark:text-slate-300 truncate"
          title={@image}
        >
          {@image}
        </p>
      </td>
      <td class="px-4 py-3 max-w-0"><.status_line id="host-status-rail" status={@status} /></td>
      <td class="px-4 py-3"></td>
    </tr>
    """
  end

  defp host_row(assigns) do
    ~H"""
    <tr
      id={"host-row-#{@status.host.id}"}
      tabindex="0"
      phx-click="open_host"
      phx-keydown="open_host"
      phx-key="Enter"
      phx-value-host_id={@status.host.id}
      aria-selected={to_string(@selected)}
      class={[
        "border-t border-slate-200 dark:border-slate-700/70 cursor-pointer focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-indigo-500",
        @selected && "bg-blue-50 dark:bg-blue-950/50 shadow-[inset_3px_0_0_0_var(--color-blue-500)]",
        !@selected && "hover:bg-slate-100 dark:hover:bg-slate-700/40"
      ]}
    >
      <td class="px-4 py-3 max-w-0">
        <p
          class="text-sm font-medium text-slate-900 dark:text-slate-100 truncate"
          title={@status.host.name}
        >
          {@status.host.name}
        </p>
        <p class="text-xs text-slate-500 dark:text-slate-400 truncate">
          {engine_label(@status.host)}
        </p>
      </td>
      <td class="px-4 py-3">
        <.platforms id={"host-platforms-#{@status.host.id}"} platforms={@status.platforms} />
      </td>
      <td class="px-4 py-3">
        <.share
          id={"host-cpus-#{@status.host.id}"}
          share={@status.reserved_cpus}
          total={@status.cpus}
          stale={!@status.online?}
        />
      </td>
      <td class="px-4 py-3">
        <span
          id={"host-memory-#{@status.host.id}"}
          class={[
            "font-mono text-xs",
            @status.online? && "text-slate-700 dark:text-slate-300",
            !@status.online? && "text-slate-500 dark:text-slate-400"
          ]}
        >
          {memory(@status.memory_gb)}
        </span>
      </td>
      <td class="px-4 py-3 max-w-0">
        <p
          :if={@status.host.engine == :k8s}
          id={"host-image-#{@status.host.id}"}
          class="font-mono text-xs text-slate-600 dark:text-slate-300 truncate"
          title={@status.host.k8s && @status.host.k8s.image}
        >
          {@status.host.k8s && @status.host.k8s.image}
        </p>
        <p
          :if={@status.host.engine != :k8s}
          id={"host-image-#{@status.host.id}"}
          class="text-xs text-slate-500 dark:text-slate-400 truncate"
        >
          Project caches
        </p>
      </td>
      <td class="px-4 py-3 max-w-0">
        <.status_line id={"host-status-#{@status.host.id}"} status={@status} />
      </td>
      <td class="px-4 py-3 text-right">
        <.icon name="pi-caret-right" class="h-4 w-4 text-slate-400" />
      </td>
    </tr>
    """
  end

  attr :id, :string, required: true
  attr :platforms, :list, required: true

  defp platforms(assigns) do
    assigns = assign(assigns, :chips, for({platform, chip} <- @platforms, platform in assigns.platforms, do: chip))

    ~H"""
    <span id={@id} class="flex flex-wrap gap-1">
      <span
        :for={{icon, label} <- @chips}
        class="inline-flex items-center gap-1 rounded-md bg-slate-200/70 dark:bg-slate-700/60 px-1.5 py-0.5 text-[11px] text-slate-700 dark:text-slate-200"
      >
        <.icon name={icon} class="size-3" />{label}
      </span>
    </span>
    """
  end

  attr :id, :string, required: true
  attr :status, :map, required: true

  defp status_line(assigns) do
    assigns = assign(assigns, :state, state(assigns.status))

    ~H"""
    <div id={@id} class="min-w-0">
      <p class="flex items-center gap-1.5 text-xs">
        <span class={["size-1.5 shrink-0 rounded-full", @state.dot]}></span>
        <span class="text-slate-700 dark:text-slate-200 truncate">{@state.label}</span>
      </p>
      <p :if={@state.since} class="mt-0.5 text-[11px] text-slate-500 dark:text-slate-400 truncate">
        {@state.since_label} <.local_time id={"#{@id}-since"} at={@state.since} />
      </p>
      <p :if={@state.detail} class="mt-0.5 text-[11px] text-slate-500 dark:text-slate-400 truncate">
        {@state.detail}
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :share, :any, default: nil
  attr :total, :any, default: nil
  attr :stale, :boolean, default: false

  defp share(%{total: nil} = assigns) do
    ~H"""
    <span id={@id} class="text-xs text-slate-500 dark:text-slate-400">—</span>
    """
  end

  defp share(assigns) do
    ~H"""
    <span
      id={@id}
      class={[
        "font-mono text-xs whitespace-nowrap",
        @stale && "text-slate-500 dark:text-slate-400",
        !@stale && "text-slate-700 dark:text-slate-300"
      ]}
    >
      {@share}<span class="text-slate-500"> of {@total}</span>
    </span>
    """
  end

  attr :changeset, Ecto.Changeset, required: true
  attr :placeholders, :boolean, required: true

  defp host_fields(assigns) do
    k8s? = Ecto.Changeset.get_field(assigns.changeset, :engine) == :k8s

    assigns =
      assigns
      |> assign(:chosen, Ecto.Changeset.get_field(assigns.changeset, :platforms))
      |> assign(:k8s?, k8s?)
      |> assign(:platform_options, if(k8s?, do: Keyword.take(@platforms, [:web]), else: @platforms))

    ~H"""
    <.input
      label="Name"
      name="sandbox_host[name]"
      id="host-name-input"
      value={Ecto.Changeset.get_field(@changeset, :name)}
      class="font-mono"
      errors={errors(@changeset, :name)}
      phx-debounce="300"
    />
    <fieldset id="host-platforms-input">
      <legend class="mb-1.5 block text-sm font-medium text-slate-700 dark:text-slate-200">
        Platforms
      </legend>
      <input type="hidden" name="sandbox_host[platforms][]" value="" />
      <div class="flex flex-wrap gap-4">
        <label
          :for={{platform, {icon, label}} <- @platform_options}
          class="flex items-center gap-2 cursor-pointer"
        >
          <input
            type="checkbox"
            id={"host-platform-#{platform}"}
            name="sandbox_host[platforms][]"
            value={platform}
            checked={platform in @chosen}
            class="h-4 w-4 rounded border-slate-300 dark:border-slate-600 accent-indigo-500 cursor-pointer"
          />
          <.icon name={icon} class="size-3.5 text-slate-500" />
          <span class="text-sm text-slate-800 dark:text-slate-200">{label}</span>
        </label>
      </div>
      <p
        :for={error <- errors(@changeset, :platforms)}
        id="host-platforms-error"
        class="mt-1.5 text-xs text-red-600"
      >
        Platforms: {error}
      </p>
      <p class="mt-1.5 text-xs text-slate-500 dark:text-slate-400">
        Rail puts a sandbox only on a host that offers its platform.
      </p>
    </fieldset>
    <input :if={@k8s?} type="hidden" name="sandbox_host[connection]" value="private" />
    <.k8s_fields :if={@k8s?} changeset={@changeset} placeholders={@placeholders} />
    <div :if={!@k8s?}>
      <.input
        type="select"
        label="Connects"
        name="sandbox_host[connection]"
        id="host-connection-input"
        value={Ecto.Changeset.get_field(@changeset, :connection)}
        options={[
          {"Through Cloudflare Access", "access"},
          {"Directly, on a private address", "private"}
        ]}
      />
      <p class="mt-1.5 text-xs text-slate-500 dark:text-slate-400">
        A host outside Rail's network reaches it only through the tunnel, with its service token, from its allowed IP.
      </p>
    </div>
    <div :if={!@k8s? and Ecto.Changeset.get_field(@changeset, :connection) == :access}>
      <.input
        label="Access client ID"
        name="sandbox_host[access_client_id]"
        id="host-access-client-id-input"
        value={Ecto.Changeset.get_field(@changeset, :access_client_id)}
        placeholder={@placeholders && "0123abcd.access"}
        class="font-mono"
        phx-debounce="300"
      />
      <p class="mt-1.5 text-xs text-slate-500 dark:text-slate-400">
        The client ID of the host's own service token, so no other host's token can speak for it.
      </p>
    </div>
    """
  end

  attr :changeset, Ecto.Changeset, required: true
  attr :placeholders, :boolean, required: true

  # Where in the cluster its sandboxes go and what they run (docs/k8s-host.md).
  defp k8s_fields(assigns) do
    k8s = Ecto.Changeset.get_field(assigns.changeset, :k8s) || %SandboxHostK8s{}
    errors = k8s_errors(assigns.changeset)

    fields = [
      {:namespace, "Namespace", "rail-sandboxes", "Where its pods and disks go; Rail may touch nothing outside it."},
      {:context, "Kubeconfig context", "gke_project_zone_cluster",
       "Empty for the kubeconfig's current one, or in-cluster."},
      {:node_selector, "Node pool", "cloud.google.com/gke-nodepool=rail-sandboxes",
       "The label of the nodes sandboxes run on, as key=value. Its CPUs and memory are the host's."},
      {:taint, "Taint", "railai.dev/sandboxes=true:NoSchedule",
       "The pool's taint, which sandboxes tolerate. Empty for none."},
      {:arch, "Architecture", "arm64", "The pool's CPUs, arm64 or amd64. Every image a pod runs needs a variant for it."},
      {:image, "Sandbox image", "us-docker.pkg.dev/project/rail/rail-sandbox:latest",
       "Rail's sandbox image as the cluster pulls it, for a project with none of its own and for browsers."},
      {:runner_image, "Runner image", "us-docker.pkg.dev/project/rail/rail-runner:<commit>",
       "Rail's runner-image build, which holds the runner its pods start with."},
      {:sandbox_url, "Rail's socket", "ws://10.128.0.2:4001/sandbox/socket",
       "Where a pod's runner dials Rail: the socket's listener on Rail's private address."},
      {:storage_class, "Storage class", "hyperdisk-balanced",
       "Empty for the cluster's default. C4A nodes take Hyperdisk only (docs/k8s/storageclass.yaml)."},
      {:disk_gb, "Checkout disk, GB", "50", "Each sandbox's checkout, with its Postgres's data."},
      {:scratch_gb, "Scratch disk, GB", "10", "Each sandbox's scratch folder."},
      {:memory_gb, "Memory, GB", "4",
       "What each sandbox's pod asks the scheduler for, or its first command's reservation when that is more."}
    ]

    values = for {field, label, placeholder, hint} <- fields, do: {field, label, placeholder, hint, Map.get(k8s, field)}
    assigns = assigns |> assign(:fields, values) |> assign(:errors, errors)

    ~H"""
    <fieldset id="host-k8s-input" class="space-y-4">
      <legend class="mb-1.5 block text-sm font-medium text-slate-700 dark:text-slate-200">
        Cluster
      </legend>
      <div :for={{field, label, placeholder, hint, value} <- @fields}>
        <.input
          label={label}
          name={"sandbox_host[k8s][#{field}]"}
          id={"host-k8s-#{field}-input"}
          value={value}
          placeholder={@placeholders && placeholder}
          class="font-mono"
          errors={Keyword.get_values(@errors, field)}
          phx-debounce="300"
        />
        <p class="mt-1.5 text-xs text-slate-500 dark:text-slate-400">{hint}</p>
      </div>
    </fieldset>
    """
  end

  attr :id, :string, required: true
  attr :k8s, :boolean, default: false

  defp setup_link(assigns) do
    assigns = assign(assigns, :url, if(assigns.k8s, do: @k8s_setup_url, else: @setup_url))

    ~H"""
    <a
      id={@id}
      href={@url}
      target="_blank"
      rel="noopener"
      class="inline-flex items-center gap-1 text-xs font-semibold text-indigo-600 dark:text-indigo-300 hover:underline rounded focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-indigo-500"
    >
      <.icon name="pi-book-open" class="size-3.5" />How hosts connect
    </a>
    """
  end

  slot :inner_block, required: true

  defp th(assigns) do
    ~H"""
    <th class="px-4 py-2.5 text-left text-[11px] font-medium uppercase tracking-[0.14em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
      {render_slot(@inner_block)}
    </th>
    """
  end

  defp state(%{host: nil, online?: true} = status),
    do: %{dot: "bg-emerald-500", label: "Ready", since: nil, since_label: nil, detail: slots(status)}

  defp state(%{host: nil, error: error}),
    do: %{dot: "bg-red-500", label: "Unreachable", since: nil, since_label: nil, detail: inspect(error)}

  defp state(%{host: %SandboxHost{engine: :k8s} = host, online?: true} = status),
    do: %{
      dot: "bg-emerald-500",
      label: "Answering",
      since: host.connected_at,
      since_label: "since",
      detail: slots(status)
    }

  defp state(%{host: %SandboxHost{engine: :k8s, seen_at: nil}, error: error}),
    do: %{dot: "bg-slate-400", label: "Never reached", since: nil, since_label: nil, detail: error}

  defp state(%{host: %SandboxHost{engine: :k8s} = host, error: error}),
    do: %{dot: "bg-amber-500", label: "Unreachable", since: host.seen_at, since_label: "last seen", detail: error}

  defp state(%{host: %SandboxHost{} = host, online?: true} = status),
    do: %{
      dot: "bg-emerald-500",
      label: "Connected",
      since: host.connected_at,
      since_label: "since",
      detail: slots(status)
    }

  defp state(%{host: %SandboxHost{connected_at: nil}}),
    do: %{dot: "bg-slate-400", label: "Never connected", since: nil, since_label: nil, detail: nil}

  defp state(%{host: %SandboxHost{} = host}),
    do: %{dot: "bg-amber-500", label: "Disconnected", since: host.seen_at, since_label: "last seen", detail: nil}

  defp slots(%{live: live, slots: nil}), do: "#{length(live)} running"
  defp slots(%{live: live, slots: slots}), do: "#{length(live)} of #{slots} running"

  defp memory(nil), do: "—"
  defp memory(gb), do: "#{gb} GB"

  defp engine_label(%SandboxHost{engine: engine}), do: Map.fetch!(@engines, engine)

  defp rail_engine(:docker), do: "Docker, run by Rail"
  defp rail_engine(:local), do: "Beside Rail, with no sandbox"

  defp modal_title(:remove, nil), do: "Remove host"
  defp modal_title(:remove, host), do: "Remove #{host.name}"
  defp modal_title(:token, nil), do: "Make new token"
  defp modal_title(:token, host), do: "New token for #{host.name}"

  defp modal_body(:remove, host),
    do:
      "Rail drops #{host.name}'s connection and starts nothing more there. A task with a sandbox there gets a new one elsewhere."

  defp modal_body(:token, host),
    do: "#{host.name}'s current token stops working at once and its connection drops, until rail-host has the new one."

  # The page's own writes show at once; everyone else's arrive with the broadcast.
  defp reload_statuses(socket) do
    socket
    |> assign(:error_message, nil)
    |> assign(:statuses, Tools.list_sandbox_hosts())
    |> assign_sheet_status()
  end

  # The sheet reads its host from the statuses, so each reload refreshes it too.
  defp assign_sheet_status(socket) do
    %{statuses: statuses, sheet_host_id: id} = socket.assigns
    assign(socket, :sheet_status, Enum.find(statuses || [], &(&1.host != nil and &1.host.id == id)))
  end

  defp refused(socket, %Ecto.Changeset{} = changeset), do: assign(socket, :changeset, changeset)
  defp refused(socket, :not_authorized), do: assign(socket, :error_message, "Only admins can change hosts.")

  defp refused(socket, :no_control_socket),
    do: assign(socket, :error_message, "A k8s host has no control token: Rail drives it through the cluster's API.")

  defp k8s_errors(%Ecto.Changeset{action: nil}), do: []

  defp k8s_errors(%Ecto.Changeset{changes: %{k8s: %Ecto.Changeset{} = k8s}} = changeset),
    do: errors(%{k8s | action: changeset.action}, nil)

  defp k8s_errors(_changeset), do: []

  defp errors(%Ecto.Changeset{action: nil}, _field), do: []

  # Every field's, as `[field: message]`, for a nested form's changeset.
  defp errors(changeset, nil) do
    for {field, {message, opts}} <- changeset.errors do
      {field, Regex.replace(~r/%{(\w+)}/, message, fn _match, key -> to_string(opts[String.to_existing_atom(key)]) end)}
    end
  end

  defp errors(changeset, field), do: changeset.errors |> Keyword.get_values(field) |> Enum.map(&elem(&1, 0))
end
