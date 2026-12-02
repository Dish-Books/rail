defmodule RailWeb.Settings.ProjectsLive do
  @moduledoc false
  use RailWeb, :live_view

  alias Rail.Projects
  alias Rail.Projects.Schemas.Project

  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Rail.PubSub, "projects")

    socket =
      socket
      |> assign(:page_title, "Projects")
      |> assign(:current_section, :projects)
      |> assign(:projects, Projects.list_projects(socket.assigns.current_scope))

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
      <div class="max-w-[90rem] mx-auto py-10 px-4 sm:px-6 lg:px-8 space-y-10" id="projects-settings">
        <div>
          <h1 class="text-2xl font-bold tracking-tight text-slate-900 dark:text-slate-100">
            Projects
          </h1>
          <p class="mt-1 text-sm text-slate-500 dark:text-slate-400">
            Manage repositories and project configurations.
          </p>
        </div>

        <.settings_nav current_scope={@current_scope} active_tab={:projects} />

        <div class="flex items-center justify-between">
          <div>
            <h2 class="text-lg font-medium text-slate-900 dark:text-slate-100">
              Registered Projects
            </h2>
            <p class="text-xs text-slate-500 dark:text-slate-400">
              All codebases configured for agent runs.
            </p>
          </div>
          <.button variant="primary" navigate={~p"/settings/projects/new"} id="new-project-button">
            New Project
          </.button>
        </div>

        <section
          class="bg-slate-50 dark:bg-slate-800 shadow rounded-lg border border-slate-200 dark:border-slate-700 overflow-hidden"
          id="projects-list-section"
        >
          <div
            :if={Enum.empty?(@projects)}
            class="p-8 text-center text-slate-500 dark:text-slate-400 text-sm"
            id="empty-projects-message"
          >
            No projects registered yet. Click "New Project" to add one.
          </div>

          <ul
            :if={not Enum.empty?(@projects)}
            role="list"
            class="divide-y divide-slate-200 dark:divide-slate-700"
            id="projects-list"
          >
            <li :for={project <- @projects} id={"project-item-#{project.id}"}>
              <.link
                navigate={~p"/settings/projects/#{project.id}"}
                id={"open-project-#{project.id}"}
                class="p-6 flex items-center justify-between gap-6 hover:bg-slate-100 dark:hover:bg-slate-700 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-indigo-500"
              >
                <div class="min-w-0 space-y-1">
                  <div class="flex items-center space-x-3">
                    <span
                      class="text-base font-semibold text-slate-900 dark:text-slate-100"
                      id={"project-name-#{project.id}"}
                    >
                      {project.name}
                    </span>
                    <span
                      :if={project.active}
                      class="inline-flex items-center rounded-md bg-green-50 dark:bg-green-500/10 px-2 py-1 text-xs font-medium text-green-700 dark:text-green-400 ring-1 ring-inset ring-green-600/20"
                      id={"project-status-#{project.id}"}
                    >
                      Active
                    </span>
                    <span
                      :if={!project.active}
                      class="inline-flex items-center rounded-md bg-slate-100 dark:bg-slate-700 px-2 py-1 text-xs font-medium text-slate-500 dark:text-slate-400 ring-1 ring-inset ring-zinc-500/20"
                      id={"project-status-#{project.id}"}
                    >
                      Inactive
                    </span>
                  </div>
                  <div class="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-slate-500 dark:text-slate-400 min-w-0">
                    <span id={"project-repo-#{project.id}"} class="min-w-0 truncate">
                      Repo:
                      <span class="font-mono text-slate-900 dark:text-slate-100">{project.github_repo}</span>
                    </span>
                    <span>•</span>
                    <span id={"project-team-key-#{project.id}"}>
                      Key:
                      <span class="font-semibold text-slate-900 dark:text-slate-100">{project.key}</span>
                    </span>
                    <span>•</span>
                    <span id={"project-branch-#{project.id}"} class="min-w-0 max-w-[16rem] truncate">
                      Branch:
                      <span class="font-mono text-slate-900 dark:text-slate-100">{project.default_branch}</span>
                    </span>
                    <span>•</span>
                    <span id={"project-ci-#{project.id}"}>
                      CI:
                      <span class="font-mono text-slate-900 dark:text-slate-100">{ci_reservation(
                        project
                      )}</span>
                    </span>
                  </div>
                </div>
                <.icon name="pi-caret-right" class="size-4 shrink-0 text-slate-400" />
              </.link>
            </li>
          </ul>
        </section>
      </div>
    </Layouts.app>
    """
  end

  def handle_info({:project_changed, project_id}, socket) do
    socket =
      case Projects.get_project(project_id) do
        {:ok, project} -> assign(socket, :projects, update_list_item(socket.assigns.projects, project))
        {:error, :not_found} -> socket
      end

    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp ci_reservation(%Project{ci_command: command}) when command in [nil, ""], do: "No CI"
  defp ci_reservation(%Project{ci_reserved_cpus: cpus}), do: format_reservation(%{reserved_cpus: cpus})

  defp update_list_item(items, %{id: id} = item) do
    if Enum.any?(items, fn current -> current.id == id end) do
      Enum.map(items, fn
        %{id: ^id} -> item
        other -> other
      end)
    else
      [item | items]
    end
  end
end
