defmodule RailWeb.Settings.ProjectLive do
  @moduledoc false
  use RailWeb, :live_view

  alias Rail.Projects
  alias Rail.Projects.Schemas.EnvFile
  alias Rail.Projects.Schemas.PlatformSettings
  alias Rail.Projects.Schemas.Project
  alias Rail.Slack
  alias Rail.Triage
  alias Rail.Users
  alias RailWeb.Components.LearningsChannelPicker

  @sections [
    general: {"General", [:name, :github_repo, :github_installation_id, :default_branch, :key, :active]},
    sandbox: {"Sandbox", [:setup_script, :sandbox_image, :account_seed_command]},
    platforms: {"Platforms", [:platform_paths, :platform_settings]},
    ci: {"CI and review", [:ci_command, :ci_timeout_minutes, :ci_reserved_cpus, :ci_reserved_memory_gb, :qa_skip_paths]},
    triage: {"Triage", [:triage_user_id, :slack_channels]}
  ]

  @index [
    general: "General",
    env: ".env",
    sandbox: "Sandbox",
    platforms: "Platforms",
    ci: "CI and review",
    triage: "Triage",
    alerts: "Slack alerts"
  ]

  def mount(params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Rail.PubSub, "projects")
    scope = socket.assigns.current_scope
    {:ok, users} = Users.list_users(scope)

    socket =
      socket
      |> assign(:current_section, :projects)
      |> assign(:projects, Projects.list_projects(scope))
      |> assign(:users, users)
      |> assign(:index, @index)
      |> assign(:outcome, nil)
      |> assign(:confirm_removals, nil)
      |> assign(:confirm_title, nil)
      |> assign(:env_file, nil)
      |> assign(:env_changeset, nil)
      |> assign(:env_params, nil)
      |> clear_env_result()
      |> assign(:slack_channel_options, [])
      |> assign(:learnings_channel_name, nil)

    case {socket.assigns.live_action, params} do
      {:new, _params} ->
        socket =
          socket
          |> assign(:page_title, "New project")
          |> assign(:project, nil)
          |> assign(:show_new, true)
          |> assign_channels([])
          |> assign_form(%Project{}, %{"default_branch" => "main", "active" => true}, nil)

        {:ok, socket}

      {:edit, %{"id" => id}} ->
        case Projects.get_project(id) do
          {:ok, project} ->
            stored = Projects.list_slack_channels(project)

            socket =
              socket
              |> assign(:page_title, project.name)
              |> assign(:project, project)
              |> assign(:show_new, false)
              |> read_env(project)
              |> assign_channels(stored)
              |> assign(:slack_channel_options, if(connected?(socket), do: slack_channel_options(stored), else: []))
              |> assign(:learnings_channel_name, if(connected?(socket), do: LearningsChannelPicker.channel_name(project)))
              |> assign_form(project, %{}, nil)

            {:ok, socket}

          {:error, :not_found} ->
            {:ok, push_navigate(socket, to: ~p"/settings/projects")}
        end
    end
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
      <div
        class="relative max-w-[90rem] mx-auto pt-10 pb-10 px-4 sm:px-6 lg:px-8 space-y-8"
        id="project-settings"
      >
        <div>
          <h1 class="text-2xl font-bold tracking-tight text-slate-900 dark:text-slate-100">
            Projects
          </h1>
          <p class="mt-1 text-sm text-slate-500 dark:text-slate-400">
            Manage repositories and project configurations.
          </p>
        </div>

        <.settings_nav current_scope={@current_scope} active_tab={:projects} />

        <div
          id="project-header"
          class="sticky -top-6 z-20 -mx-4 sm:-mx-6 lg:-mx-8 px-4 sm:px-6 lg:px-8 pt-6 pb-4 bg-white dark:bg-slate-900 border-b border-slate-200 dark:border-slate-700"
        >
          <div class="flex items-end justify-between gap-6">
            <div class="space-y-2 min-w-0">
              <.link
                navigate={~p"/settings/projects"}
                id="back-to-projects"
                class="inline-flex items-center gap-1 text-xs font-medium text-slate-500 dark:text-slate-400 hover:text-slate-900 dark:hover:text-slate-100 rounded focus-visible:outline-2 focus-visible:outline-indigo-500"
              >
                <.icon name="pi-arrow-left" class="size-3.5" />Projects
              </.link>
              <h2
                :if={@show_new}
                class="text-xl font-bold tracking-tight text-slate-900 dark:text-slate-100"
              >
                New project
              </h2>
              <p :if={@show_new} class="text-xs text-slate-500 dark:text-slate-400">
                Creates the project. Its <span class="font-mono">.env</span>, Slack channels and Slack alerts open once it exists.
              </p>
              <div :if={!@show_new} class="flex items-center gap-3 min-w-0">
                <h2
                  id="project-title"
                  class="text-xl font-bold tracking-tight text-slate-900 dark:text-slate-100 truncate"
                >
                  {@project.name}
                </h2>
                <span
                  :if={@project.active}
                  class="inline-flex items-center rounded-md bg-green-50 dark:bg-green-500/10 px-2 py-1 text-xs font-medium text-green-700 dark:text-green-400 ring-1 ring-inset ring-green-600/20"
                >
                  Active
                </span>
                <span
                  :if={!@project.active}
                  class="inline-flex items-center rounded-md bg-slate-100 dark:bg-slate-700 px-2 py-1 text-xs font-medium text-slate-500 dark:text-slate-400 ring-1 ring-inset ring-zinc-500/20"
                >
                  Inactive
                </span>
              </div>
              <div
                :if={!@show_new}
                class="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-slate-500 dark:text-slate-400 min-w-0"
              >
                <span class="min-w-0 truncate">
                  Repo:
                  <span class="font-mono text-slate-900 dark:text-slate-100">{@project.github_repo}</span>
                </span>
                <span>•</span>
                <span>
                  Key:
                  <span class="font-semibold text-slate-900 dark:text-slate-100">{@project.key}</span>
                </span>
                <span>•</span>
                <span class="min-w-0 max-w-[16rem] truncate">
                  Branch:
                  <span class="font-mono text-slate-900 dark:text-slate-100">{@project.default_branch}</span>
                </span>
                <span>•</span>
                <span>
                  CI:
                  <span class="font-mono text-slate-900 dark:text-slate-100">{ci_reservation(@project)}</span>
                </span>
              </div>
            </div>
            <div class="flex flex-wrap items-center justify-end gap-x-3 gap-y-2 shrink-0 max-w-[40rem]">
              <span
                :if={@status == :unsaved}
                id="project-status-unsaved"
                class="inline-flex items-center gap-2 text-sm text-slate-700 dark:text-slate-200"
              >
                <span class="size-2 rounded-full bg-indigo-400"></span>
                <span>Unsaved changes</span>
              </span>
              <span
                :if={@status == :error}
                id="project-status-error"
                class="inline-flex items-center gap-2 text-sm text-red-600 dark:text-red-400"
              >
                <.icon name="pi-warning-circle" class="size-4" />
                <span>Nothing was saved. Fix the {@error_noun} marked in {@error_titles}.</span>
              </span>
              <span
                :if={@status == :saved}
                id="project-saved"
                class="inline-flex items-center gap-1.5 text-sm text-emerald-600 dark:text-emerald-400"
              >
                <.icon name="pi-check-bold" class="size-3.5" />Saved
              </span>
              <.button
                :if={!@show_new}
                id="discard-project-button"
                phx-click="discard"
                disabled={!@show_save}
              >
                Discard
              </.button>
              <.button
                :if={!@show_new}
                variant="primary"
                id="save-project-button"
                phx-click="save"
                disabled={!@show_save}
                phx-disable-with="Saving…"
              >
                Save
              </.button>
              <.button :if={@show_new} id="cancel-project-button" navigate={~p"/settings/projects"}>Cancel</.button>
              <.button
                :if={@show_new}
                variant="primary"
                id="save-project-button"
                phx-click="save"
                phx-disable-with="Creating…"
              >
                Create project
              </.button>
            </div>
          </div>
        </div>

        <.form
          for={@changeset}
          id="project-form"
          phx-change="validate"
          phx-submit="save"
          class="hidden"
        >
        </.form>

        <div class="grid grid-cols-[13rem_minmax(0,1fr)] gap-10 items-start">
          <nav
            id="project-section-index"
            aria-label="Project settings"
            class="sticky top-36 space-y-0.5"
          >
            <.index_entry
              :for={{key, title} <- @index}
              key={key}
              title={title}
              mark={@marks[key]}
              disabled={@show_new and key == :env}
            />
          </nav>

          <div class="min-w-0 max-w-4xl space-y-6">
            <.card id="general" title="General" hint="The repository, its branch and its key.">
              <div class="grid grid-cols-2 gap-4">
                <.text_field
                  changeset={@changeset}
                  field={:name}
                  id="project-name"
                  label="Project Name"
                />
                <.text_field
                  changeset={@changeset}
                  field={:github_repo}
                  id="project-github-repo"
                  label="GitHub Repository"
                  placeholder="owner/repository"
                />
                <.text_field
                  changeset={@changeset}
                  field={:github_installation_id}
                  id="project-installation-id"
                  label="Installation ID"
                  type="number"
                />
                <.text_field
                  changeset={@changeset}
                  field={:default_branch}
                  id="project-default-branch"
                  label="Default Branch"
                  mono
                />
                <.text_field
                  changeset={@changeset}
                  field={:key}
                  id="project-key"
                  label="Key"
                  placeholder="e.g. RAIL"
                  hint="Names its issues, as in KEY-12. Fixed once the project has issues."
                  hint_id="project-key-hint"
                />
              </div>
              <div class="pt-1">
                <label class="inline-flex items-center gap-2 text-sm font-medium text-slate-900 dark:text-slate-100 cursor-pointer">
                  <input type="hidden" name="project[active]" value="false" form="project-form" />
                  <input
                    type="checkbox"
                    role="switch"
                    name="project[active]"
                    id="project-active-input"
                    value="true"
                    form="project-form"
                    checked={Ecto.Changeset.get_field(@changeset, :active) == true}
                    class="peer sr-only"
                  />
                  <span class="relative h-5 w-9 shrink-0 rounded-full bg-slate-300 dark:bg-slate-600 transition-colors peer-checked:bg-indigo-600 peer-focus-visible:outline-2 peer-focus-visible:outline-indigo-500 after:absolute after:top-0.5 after:left-0.5 after:size-4 after:rounded-full after:bg-white after:transition-transform peer-checked:after:translate-x-4"></span>
                  Active project
                </label>
              </div>
            </.card>

            <.card
              :if={!@show_new}
              id="env"
              title=".env"
              hint="The variables every task checkout's .env sets."
            >
              <.env_file_table
                changeset={@env_changeset}
                project_name={@project.name}
                saved={@env_saved}
                refused={@env_refused}
              />
            </.card>
            <.card :if={@show_new} id="env" title=".env" hint="Opens once the project exists.">
              <p class="text-sm text-slate-500 dark:text-slate-400">
                Create the project first. Rail keeps its <span class="font-mono">.env</span>
                encrypted and writes it into every task checkout.
              </p>
            </.card>

            <.card
              id="sandbox"
              title="Sandbox"
              hint="What runs before agents start in a task's checkout, and the image they run in."
            >
              <.text_field
                changeset={@changeset}
                field={:setup_script}
                id="project-setup-script"
                label="Setup Script"
                placeholder="bin/setup"
                hint="Runs once in each new task's checkout, from its root, before any agent starts there except Plan's, which starts beside it. The checkout stays on the task's sandbox's disk between turns, so it runs once per task."
              />
              <.text_field
                changeset={@changeset}
                field={:sandbox_image}
                id="project-sandbox-image"
                label="Sandbox Image"
                placeholder="ghcr.io/dish-books/rail-sandbox:main"
                mono
                hint="The image every task's pod and every pass runs, which the project's own CI builds and pushes: its toolchain, rail-runner and claude copied from ghcr.io/dish-books/rail-runner, and a checkout of the default branch at /workspace with its dependencies built. Nothing runs for the project without one. Other containers its pods need, such as its database, go in .rail/sandbox.yml."
              />
              <.text_field
                changeset={@changeset}
                field={:account_seed_command}
                id="project-account-seed-command"
                label="Account Seed"
                placeholder="mise exec -- mix run scripts/seed_account.exs"
                mono
                hint="Runs from the checkout's root once for each agent that opens a browser, in that agent's sandbox. It creates a user and an organization and prints the magic link to sign in with. Leave empty to sign in as the QA and Demo prompts say."
              />
            </.card>

            <.card
              id="platforms"
              title="Platforms"
              hint="Which paths are iOS's or Android's, and each one's setup and CI."
            >
              <div>
                <label
                  for="project-platform-paths-input"
                  class="block text-sm font-medium text-slate-900 dark:text-slate-100"
                >
                  Paths
                </label>
                <textarea
                  name="project[platform_paths]"
                  id="project-platform-paths-input"
                  form="project-form"
                  rows="3"
                  placeholder="mobile/ios/** ios\nmobile/android/** android"
                  class="mt-1 block w-full rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 px-3 py-2 text-sm text-slate-900 dark:text-slate-100 shadow-sm font-mono placeholder:text-slate-400 dark:placeholder:text-slate-500 focus:outline-none focus:ring-2 focus:ring-indigo-500"
                >{platform_paths_text(@changeset)}</textarea>
                <p class="mt-1 text-xs text-slate-500 dark:text-slate-400">
                  One `glob platform` to a line, the platform web, ios or android; the first that matches a path wins, and a path none matches is web's.
                  A task spans the platforms its plan and its diff touch, and gets CI, QA and a demo on each. The other cards' settings and CI are web's.
                </p>
                <p
                  :if={@field_errors[:platform_paths] || platform_paths_invalid?(@changeset)}
                  class="mt-1 text-xs text-red-600 dark:text-red-400"
                  id="project-platform-paths-error"
                >
                  Each line needs a glob and one of web, ios or android.
                </p>
              </div>
              <div class="grid grid-cols-2 gap-4">
                <.platform_fields
                  :for={{platform, index} <- Enum.with_index([:ios, :android])}
                  platform={platform}
                  index={index}
                  changeset={@changeset}
                />
              </div>
            </.card>

            <.card
              id="ci"
              title="CI and review"
              hint="The suite each engineer commit runs, and the files QA and the demo skip."
            >
              <.text_field
                changeset={@changeset}
                field={:ci_command}
                id="project-ci-command"
                label="Command"
                placeholder="mise run ci"
                mono
                hint="Runs in the task's checkout on every commit the engineer finishes. A failure goes back to the engineer, and a change goes to review only once it passes. Leave it empty to skip CI."
              />
              <div class="grid grid-cols-3 gap-4">
                <div class="min-w-0">
                  <label
                    for="project-ci-timeout-input"
                    class="block text-sm font-medium text-slate-900 dark:text-slate-100"
                  >
                    Timeout
                  </label>
                  <div class={[
                    "mt-1 flex items-center pr-3 rounded-md border bg-white dark:bg-slate-900 shadow-sm focus-within:ring-1",
                    @field_errors[:ci_timeout_minutes] &&
                      "border-red-500 dark:border-red-500/80 focus-within:ring-red-500",
                    !@field_errors[:ci_timeout_minutes] &&
                      "border-slate-200 dark:border-slate-700/80 focus-within:border-indigo-500 focus-within:ring-indigo-500"
                  ]}>
                    <input
                      type="number"
                      min="1"
                      name="project[ci_timeout_minutes]"
                      id="project-ci-timeout-input"
                      form="project-form"
                      value={field_value(@changeset, :ci_timeout_minutes)}
                      aria-invalid={@field_errors[:ci_timeout_minutes] && "true"}
                      aria-describedby={
                        @field_errors[:ci_timeout_minutes] && "project-ci-timeout-error"
                      }
                      class="block w-full min-w-0 !border-0 !bg-transparent px-3 py-2 text-sm text-slate-900 dark:text-slate-100 focus:outline-none focus:ring-0"
                    />
                    <span class="shrink-0 text-sm text-slate-500 dark:text-slate-400">minutes</span>
                  </div>
                </div>
                <div class="min-w-0">
                  <label
                    for="project-ci-cpus-input"
                    class="block text-sm font-medium text-slate-900 dark:text-slate-100"
                  >
                    CPUs
                  </label>
                  <div class={[
                    "mt-1 flex items-center pr-3 rounded-md border bg-white dark:bg-slate-900 shadow-sm focus-within:ring-1",
                    @field_errors[:ci_reserved_cpus] &&
                      "border-red-500 dark:border-red-500/80 focus-within:ring-red-500",
                    !@field_errors[:ci_reserved_cpus] &&
                      "border-slate-200 dark:border-slate-700/80 focus-within:border-indigo-500 focus-within:ring-indigo-500"
                  ]}>
                    <input
                      type="number"
                      min="1"
                      name="project[ci_reserved_cpus]"
                      id="project-ci-cpus-input"
                      form="project-form"
                      value={field_value(@changeset, :ci_reserved_cpus)}
                      aria-invalid={@field_errors[:ci_reserved_cpus] && "true"}
                      aria-describedby={@field_errors[:ci_reserved_cpus] && "project-ci-cpus-error"}
                      class="block w-full min-w-0 !border-0 !bg-transparent px-3 py-2 text-sm text-slate-900 dark:text-slate-100 focus:outline-none focus:ring-0"
                    />
                    <span class="shrink-0 text-sm text-slate-500 dark:text-slate-400">CPUs</span>
                  </div>
                </div>
                <div class="min-w-0">
                  <label
                    for="project-ci-memory-input"
                    class="block text-sm font-medium text-slate-900 dark:text-slate-100"
                  >
                    Memory
                  </label>
                  <div class={[
                    "mt-1 flex items-center pr-3 rounded-md border bg-white dark:bg-slate-900 shadow-sm focus-within:ring-1",
                    @field_errors[:ci_reserved_memory_gb] &&
                      "border-red-500 dark:border-red-500/80 focus-within:ring-red-500",
                    !@field_errors[:ci_reserved_memory_gb] &&
                      "border-slate-200 dark:border-slate-700/80 focus-within:border-indigo-500 focus-within:ring-indigo-500"
                  ]}>
                    <input
                      type="number"
                      min="1"
                      name="project[ci_reserved_memory_gb]"
                      id="project-ci-memory-input"
                      form="project-form"
                      value={field_value(@changeset, :ci_reserved_memory_gb)}
                      placeholder="none reserved"
                      aria-invalid={@field_errors[:ci_reserved_memory_gb] && "true"}
                      aria-describedby={
                        @field_errors[:ci_reserved_memory_gb] && "project-ci-memory-error"
                      }
                      class="block w-full min-w-0 !border-0 !bg-transparent px-3 py-2 text-sm text-slate-900 dark:text-slate-100 focus:outline-none focus:ring-0"
                    />
                    <span class="shrink-0 text-sm text-slate-500 dark:text-slate-400">GB</span>
                  </div>
                </div>
              </div>
              <p id="project-ci-cpus-help" class="text-xs text-slate-500 dark:text-slate-400">
                Each CI run's pod asks Kubernetes for this many and runs its suite on them. A change applies from the next CI run.
              </p>
              <p
                :if={@field_errors[:ci_timeout_minutes]}
                class="text-xs text-red-600 dark:text-red-400"
                id="project-ci-timeout-error"
              >
                {elem(@field_errors[:ci_timeout_minutes], 0)}
              </p>
              <p
                :if={@field_errors[:ci_reserved_cpus]}
                class="text-xs text-red-600 dark:text-red-400"
                id="project-ci-cpus-error"
              >
                {elem(@field_errors[:ci_reserved_cpus], 0)}
              </p>
              <p
                :if={@field_errors[:ci_reserved_memory_gb]}
                class="text-xs text-red-600 dark:text-red-400"
                id="project-ci-memory-error"
              >
                {elem(@field_errors[:ci_reserved_memory_gb], 0)}
              </p>
              <div>
                <label
                  for="project-qa-skip-paths-input"
                  class="block text-sm font-medium text-slate-900 dark:text-slate-100"
                >
                  Files Nobody Sees
                </label>
                <textarea
                  name="project[qa_skip_paths]"
                  id="project-qa-skip-paths-input"
                  form="project-form"
                  rows="4"
                  class="mt-1 block w-full rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 px-3 py-2 text-sm text-slate-900 dark:text-slate-100 shadow-sm font-mono focus:outline-none focus:ring-2 focus:ring-indigo-500"
                >{Enum.join(Ecto.Changeset.get_field(@changeset, :qa_skip_paths) || [], "\n")}</textarea>
                <p class="mt-1 text-xs text-slate-500 dark:text-slate-400">
                  One glob to a line, from the repository's root, such as <code class="font-mono">**/*_test.exs</code>. A round after the first
                  that changed only these files gets the code reviewer but no QA or demo. Leave empty to run them every round.
                </p>
              </div>
            </.card>

            <.card
              id="triage"
              title="Triage"
              hint="Whose MCP connections triage uses, and the Slack channels it reads."
            >
              <div>
                <label
                  for="project-triage-user-input"
                  class="block text-sm font-medium text-slate-900 dark:text-slate-100"
                >
                  Triage uses the MCP connections of
                </label>
                <select
                  name="project[triage_user_id]"
                  id="project-triage-user-input"
                  form="project-form"
                  class="mt-1 block w-full rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 px-3 py-2 text-sm text-slate-900 dark:text-slate-100 shadow-sm focus:outline-none focus:ring-2 focus:ring-indigo-500"
                >
                  <option value="">Nobody, triage reads the code alone</option>
                  <option
                    :for={user <- @users}
                    value={user.id}
                    selected={Ecto.Changeset.get_field(@changeset, :triage_user_id) == user.id}
                  >
                    {user.name || user.login}
                  </option>
                </select>
                <p class="mt-1 text-xs text-slate-500 dark:text-slate-400">
                  A triage pass calls the MCP tools its role allows on this person's connections.
                </p>
              </div>
              <div class="pt-4 border-t border-slate-200 dark:border-slate-700">
                <.triage_channel_list
                  :if={!@show_new}
                  options={@slack_channel_options}
                  selection={@channel_selection}
                  error={@channels_error}
                />
                <p
                  :if={@show_new}
                  id="slack-channels-later"
                  class="text-xs text-slate-500 dark:text-slate-400"
                >
                  Slack channels open once the project exists.
                </p>
              </div>
            </.card>

            <.card id="alerts" title="Slack alerts" hint="Saves when picked.">
              <.live_component
                :if={!@show_new}
                module={LearningsChannelPicker}
                id="learnings-channel-picker"
                current_scope={@current_scope}
                project={@project}
                channel_name={@learnings_channel_name}
              />
              <p :if={@show_new} class="text-xs text-slate-500 dark:text-slate-400">
                Opens once the project exists.
              </p>
            </.card>
          </div>
        </div>
      </div>
    </Layouts.app>

    <div
      :if={@confirm_removals}
      id="remove-channels-overlay"
      class="fixed inset-0 z-50 flex items-start justify-center bg-zinc-950/60 p-4 pt-40"
      phx-window-keydown="cancel_save"
      phx-key="Escape"
    >
      <.focus_wrap
        id="remove-channels-modal"
        role="dialog"
        aria-modal="true"
        aria-labelledby="remove-channels-title"
        phx-mounted={JS.focus(to: "#cancel-remove-channels-button")}
        class="w-full max-w-md rounded-lg bg-slate-50 dark:bg-slate-800 p-6 shadow-xl ring-1 ring-slate-200 dark:ring-slate-700 space-y-4"
      >
        <h2
          id="remove-channels-title"
          class="text-base font-semibold text-slate-900 dark:text-slate-100"
        >
          {@confirm_title}
        </h2>
        <p :for={removal <- @confirm_removals} class="text-sm text-slate-600 dark:text-slate-300">
          Removing #{removal.name} deletes {removal.threads} triage {if removal.threads == 1,
            do: "thread",
            else: "threads"}, along with their items, chat and the record of what was posted.
        </p>
        <p class="text-sm text-slate-600 dark:text-slate-300">
          Nothing on this page is saved until you choose.
        </p>
        <div class="flex justify-end gap-2 pt-2 border-t border-slate-200 dark:border-slate-700">
          <.button id="cancel-remove-channels-button" phx-click="cancel_save">Keep them</.button>
          <.button variant="danger_solid" id="confirm-remove-channels-button" phx-click="confirm_save">
            Remove and save
          </.button>
        </div>
      </.focus_wrap>
    </div>
    """
  end

  def handle_event("validate", %{"project" => params}, socket) do
    socket = socket |> assign(:outcome, nil) |> assign_form(socket.assigns.project || %Project{}, params, :validate)
    {:noreply, socket}
  end

  def handle_event("validate_env_file", %{"env_file" => params}, socket) do
    changeset = %{EnvFile.changeset(socket.assigns.env_file, params) | action: :validate}

    socket =
      socket
      |> assign(:outcome, nil)
      |> assign(:env_changeset, changeset)
      |> assign(:env_params, params)
      |> clear_env_result()
      |> assign_marks()

    {:noreply, socket}
  end

  def handle_event("change_channels", params, socket) do
    socket =
      socket
      |> assign(:outcome, nil)
      |> assign(:channel_selection, channel_selection(params))
      |> assign(:channels_error, nil)
      |> assign_marks()

    {:noreply, socket}
  end

  def handle_event("save", _params, %{assigns: %{project: nil}} = socket) do
    case Projects.create_project(socket.assigns.current_scope, socket.assigns.params) do
      {:ok, project} ->
        {:noreply, push_navigate(socket, to: ~p"/settings/projects/#{project.id}")}

      {:error, %Ecto.Changeset{} = changeset} ->
        socket = socket |> assign(:outcome, :error) |> assign_changeset(changeset, socket.assigns.params)
        {:noreply, socket}
    end
  end

  def handle_event("save", _params, %{assigns: %{show_save: false}} = socket), do: {:noreply, socket}
  def handle_event("save", _params, socket), do: {:noreply, save(socket, false)}

  def handle_event("confirm_save", _params, socket) do
    socket = socket |> assign(:confirm_removals, nil) |> save(true)
    {:noreply, socket}
  end

  def handle_event("cancel_save", _params, socket), do: {:noreply, assign(socket, :confirm_removals, nil)}

  def handle_event("discard", _params, %{assigns: %{project: %Project{} = project, env_file: env_file}} = socket) do
    socket =
      socket
      |> assign(:outcome, nil)
      |> assign(:env_changeset, EnvFile.changeset(env_file, %{}))
      |> assign(:env_params, nil)
      |> clear_env_result()
      |> assign(:channel_selection, socket.assigns.saved_selection)
      |> assign(:channels_error, nil)
      |> assign_form(project, %{}, nil)

    {:noreply, socket}
  end

  def handle_info({:project_changed, id}, %{assigns: %{project: %Project{id: id} = previous}} = socket) do
    {:ok, project} = Projects.get_project(id)
    kept = Map.take(socket.assigns.params, Enum.map(socket.assigns.unsaved_fields, &Atom.to_string/1))
    name = LearningsChannelPicker.channel_name(project, previous, socket.assigns.learnings_channel_name)
    %{changeset: refused, channels_error: channels_error} = socket.assigns

    socket =
      socket
      |> assign(:project, project)
      |> assign(:page_title, project.name)
      |> assign(:projects, update_list_item(socket.assigns.projects, project))
      |> assign(:learnings_channel_name, name)
      |> merge_channels(Projects.list_slack_channels(project))
      |> reread_env(project)
      |> assign_form(project, kept, refused.action)
      |> keep_refusals(refused, channels_error)

    {:noreply, socket}
  end

  def handle_info({:project_changed, id}, socket) do
    socket =
      case Projects.get_project(id) do
        {:ok, project} -> assign(socket, :projects, update_list_item(socket.assigns.projects, project))
        {:error, :not_found} -> socket
      end

    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp save(socket, confirmed) do
    %{project: project, current_scope: scope, params: params} = socket.assigns
    entries = if socket.assigns.channels_unsaved, do: channel_entries(socket.assigns)
    removals = if entries, do: channel_removals(socket.assigns, entries), else: []

    attrs = %{
      project: if(entries, do: Map.put(params, "slack_channels", entries), else: params),
      env_file: if(socket.assigns.env_unsaved, do: socket.assigns.env_params)
    }

    if removals != [] and not confirmed do
      socket |> assign(:confirm_removals, removals) |> assign(:confirm_title, removals_title(removals))
    else
      case Projects.save_project_settings(scope, project, attrs) do
        {:ok, %{project: saved, env_file: env_result}} ->
          socket
          |> assign(:project, saved)
          |> assign(:page_title, saved.name)
          |> assign(:projects, update_list_item(socket.assigns.projects, saved))
          |> assign_channels(saved.slack_channels)
          |> written_env(env_result)
          |> assign(:outcome, :saved)
          |> assign_form(saved, %{}, nil)

        {:error, %{project: changeset, env_file: env_changeset}} ->
          env_display = env_changeset && %{EnvFile.changeset(socket.assigns.env_file, attrs.env_file) | action: :save}

          socket
          |> assign(:outcome, :error)
          |> assign(:env_changeset, env_display || socket.assigns.env_changeset)
          |> assign(:channels_error, channel_error(changeset))
          |> assign_changeset(changeset, params)
      end
    end
  end

  defp written_env(socket, nil), do: socket

  defp written_env(socket, {:ok, %{written: written, refused: refused}}) do
    file = Ecto.Changeset.apply_changes(socket.assigns.env_changeset)

    socket
    |> assign(:env_file, file)
    |> assign(:env_changeset, EnvFile.changeset(file, %{}))
    |> assign(:env_params, nil)
    |> assign(:env_saved, saved_message(written))
    |> assign(:env_refused, refused)
  end

  defp reread_env(%{assigns: %{env_unsaved: true}} = socket, _project), do: socket

  defp reread_env(socket, project) do
    reread = read_env(socket, project)

    if rows(reread.assigns.env_file) == rows(socket.assigns.env_file),
      do: socket,
      else: clear_env_result(reread)
  end

  defp read_env(socket, project) do
    {:ok, %EnvFile{} = env_file} = Projects.read_env_file(socket.assigns.current_scope, project)

    socket
    |> assign(:env_file, env_file)
    |> assign(:env_changeset, EnvFile.changeset(env_file, %{}))
    |> assign(:env_params, nil)
  end

  defp clear_env_result(socket) do
    socket |> assign(:env_saved, nil) |> assign(:env_refused, [])
  end

  defp assign_channels(socket, stored) do
    selection = Map.new(stored, &{&1.external_id, %{bot_triage_enabled: &1.bot_triage_enabled, external: &1.external}})

    socket
    |> assign(:channel_ids, Map.new(stored, &{&1.external_id, &1.id}))
    |> assign(:saved_selection, selection)
    |> assign(:channel_selection, selection)
    |> assign(:channels_error, nil)
  end

  defp merge_channels(%{assigns: %{channels_unsaved: false}} = socket, stored) do
    socket |> assign_channels(stored) |> add_unlisted(stored)
  end

  defp merge_channels(socket, stored) do
    %{channel_ids: known, channel_selection: selection} = socket.assigns
    saved = Map.new(stored, &{&1.external_id, %{bot_triage_enabled: &1.bot_triage_enabled, external: &1.external}})
    ids = Map.new(stored, &{&1.external_id, &1.id})

    merged =
      selection
      |> Map.drop(Map.keys(known) -- Map.keys(ids))
      |> Map.merge(Map.drop(saved, Map.keys(known)))

    socket
    |> assign(:channel_ids, ids)
    |> assign(:saved_selection, saved)
    |> assign(:channel_selection, merged)
    |> add_unlisted(stored)
  end

  defp add_unlisted(socket, stored) do
    listed = MapSet.new(socket.assigns.slack_channel_options, & &1.id)

    unlisted =
      for channel <- stored, not MapSet.member?(listed, channel.external_id) do
        %{id: channel.external_id, name: channel.name, workspace_id: channel.slack_workspace_id, unlisted: true}
      end

    assign(socket, :slack_channel_options, socket.assigns.slack_channel_options ++ unlisted)
  end

  defp channel_entries(%{channel_selection: selection, slack_channel_options: options, channel_ids: ids}) do
    for %{id: external_id} = option <- options, Map.has_key?(selection, external_id) do
      %{
        "id" => ids[external_id],
        "external_id" => external_id,
        "name" => option.name,
        "slack_workspace_id" => option.workspace_id,
        "bot_triage_enabled" => selection[external_id].bot_triage_enabled,
        "external" => selection[external_id].external
      }
    end
  end

  defp assign_form(socket, target, params, action) do
    changeset = %{Project.changeset(target, params) | action: action}
    assign_changeset(socket, changeset, params)
  end

  defp keep_refusals(%{assigns: %{outcome: :error}} = socket, refused, channels_error) do
    %{changeset: changeset, params: params, unsaved_fields: fields, channels_unsaved: channels_unsaved} = socket.assigns

    fields_carried =
      for {field, _error} = error <- refused.errors,
          field in fields,
          not Keyword.has_key?(changeset.errors, field),
          do: error

    carried =
      if channels_unsaved and is_binary(channels_error),
        do: [{:slack_channels, {channels_error, []}} | fields_carried],
        else: fields_carried

    changeset = %{changeset | errors: changeset.errors ++ carried, valid?: changeset.valid? and carried == []}
    assign_changeset(socket, changeset, params)
  end

  defp keep_refusals(socket, _refused, _channels_error), do: socket

  defp assign_changeset(socket, changeset, params) do
    socket
    |> assign(:changeset, changeset)
    |> assign(:params, params)
    |> assign(:field_errors, if(changeset.action, do: changeset.errors, else: []))
    |> assign_marks()
  end

  defp assign_marks(socket) do
    %{changeset: changeset, project: project, env_changeset: env_changeset} = socket.assigns

    errored =
      if changeset.action in [:insert, :update],
        do: changeset |> Ecto.Changeset.traverse_errors(& &1) |> Map.keys(),
        else: []

    env_errored = is_struct(env_changeset, Ecto.Changeset) and env_changeset.action == :save and not env_changeset.valid?
    fields = if project, do: calculate_unsaved_fields(changeset, project), else: []
    env_unsaved = calculate_env_unsaved(env_changeset, socket.assigns.env_file)
    channels_unsaved = project != nil and socket.assigns.channel_selection != socket.assigns.saved_selection
    marks = calculate_marks(errored, fields, env_errored, env_unsaved, channels_unsaved)
    unsaved = fields != [] or env_unsaved or channels_unsaved

    status =
      cond do
        socket.assigns.outcome == :saved -> :saved
        socket.assigns.outcome == :error and :error in Map.values(marks) -> :error
        unsaved -> :unsaved
        true -> nil
      end

    socket
    |> assign(:unsaved_fields, fields)
    |> assign(:env_unsaved, env_unsaved)
    |> assign(:channels_unsaved, channels_unsaved)
    |> assign(:marks, marks)
    |> assign(:status, status)
    |> assign(:show_save, unsaved)
    |> assign(:error_titles, join_titles(for {key, title} <- @index, marks[key] == :error, do: title))
    |> assign(:error_noun, error_noun(errored, env_errored))
  end

  defp calculate_env_unsaved(%Ecto.Changeset{} = env_changeset, env_file),
    do: rows(Ecto.Changeset.apply_changes(env_changeset)) != rows(env_file)

  defp calculate_env_unsaved(nil, _env_file), do: false

  defp calculate_marks(errored, fields, env_errored, env_unsaved, channels_unsaved) do
    env_mark =
      cond do
        env_errored -> :error
        env_unsaved -> :unsaved
        true -> nil
      end

    for {key, {_title, keys}} <- @sections, into: %{env: env_mark} do
      cond do
        Enum.any?(keys, &(&1 in errored)) -> {key, :error}
        Enum.any?(keys, &(&1 in fields)) or (key == :triage and channels_unsaved) -> {key, :unsaved}
        true -> {key, nil}
      end
    end
  end

  defp calculate_unsaved_fields(changeset, project) do
    cleared = for {field, {_message, opts}} <- changeset.errors, opts[:validation] == :required, do: field

    for {_key, {_title, keys}} <- @sections,
        field <- keys,
        field != :slack_channels,
        field in cleared or
          comparable(field, Ecto.Changeset.get_field(changeset, field)) != comparable(field, Map.get(project, field)),
        do: field
  end

  defp field_value(%Ecto.Changeset{params: %{} = params} = changeset, field),
    do: Map.get(params, Atom.to_string(field), Ecto.Changeset.get_field(changeset, field))

  defp comparable(:platform_settings, settings) do
    settings
    |> Enum.map(&Map.delete(Map.from_struct(&1), :id))
    |> Enum.reject(&(&1 == Map.delete(Map.from_struct(%PlatformSettings{platform: &1.platform}), :id)))
    |> Enum.sort_by(& &1.platform)
  end

  defp comparable(:platform_paths, rules), do: Enum.map(rules, &Map.delete(Map.from_struct(&1), :id))
  defp comparable(_field, value), do: value

  defp rows(%EnvFile{variables: variables}), do: Enum.map(variables, &{&1.name, &1.value})

  defp error_noun([], true), do: "row"
  defp error_noun([_one], false), do: "field"
  defp error_noun(_errored, _env_errored), do: "fields"

  defp removals_title([%{name: name}]), do: "Remove ##{name}?"
  defp removals_title(_removals), do: "Remove these channels?"

  defp join_titles([]), do: ""
  defp join_titles([title]), do: title
  defp join_titles(titles), do: Enum.join(Enum.drop(titles, -1), ", ") <> " and " <> List.last(titles)

  defp channel_error(changeset) do
    messages =
      changeset
      |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
      |> Map.get(:slack_channels, [])
      |> Enum.flat_map(&Map.get(&1, :external_id, []))
      |> Enum.uniq()

    if messages == [], do: nil, else: Enum.map_join(messages, " ", &"A channel #{&1}.")
  end

  defp saved_message(0), do: "Saved"
  defp saved_message(1), do: "Saved, and written to 1 task checkout"
  defp saved_message(checkouts), do: "Saved, and written to #{checkouts} task checkouts"

  defp platform_paths_text(changeset) do
    changeset |> Ecto.Changeset.get_field(:platform_paths) |> Enum.map_join("\n", &"#{&1.glob} #{&1.platform}")
  end

  defp platform_paths_invalid?(%Ecto.Changeset{changes: %{platform_paths: rules}}), do: Enum.any?(rules, &(not &1.valid?))
  defp platform_paths_invalid?(%Ecto.Changeset{}), do: false

  defp ci_reservation(%Project{ci_command: command}) when command in [nil, ""], do: "No CI"
  defp ci_reservation(%Project{ci_reserved_cpus: cpus}), do: format_reservation(%{reserved_cpus: cpus})

  defp slack_channel_options(stored) do
    listed =
      Enum.flat_map(Projects.list_slack_workspaces(), fn workspace ->
        case Slack.list_channels(workspace) do
          {:ok, channels} ->
            Enum.map(channels, &%{id: &1["id"], name: &1["name"], workspace_id: workspace.id, unlisted: false})

          {:error, _unreachable} ->
            []
        end
      end)

    listed_ids = MapSet.new(listed, & &1.id)

    unlisted =
      for channel <- stored, not MapSet.member?(listed_ids, channel.external_id) do
        %{id: channel.external_id, name: channel.name, workspace_id: channel.slack_workspace_id, unlisted: true}
      end

    listed ++ unlisted
  end

  defp channel_removals(assigns, entries) do
    kept = MapSet.new(entries, & &1["external_id"])
    names = Map.new(assigns.slack_channel_options, &{&1.id, &1.name})

    removed = Enum.reject(assigns.channel_ids, fn {external_id, _row_id} -> MapSet.member?(kept, external_id) end)
    counts = Triage.count_triage_threads(slack_channel_id: Enum.map(removed, &elem(&1, 1)), group_by: :slack_channel_id)

    for {external_id, row_id} <- removed, threads = Map.get(counts, row_id, 0), threads > 0 do
      %{name: names[external_id], threads: threads}
    end
  end

  defp channel_selection(params) do
    for {id, %{"included" => "true"} = channel} <- Map.get(params, "channels", %{}), into: %{} do
      {id, %{bot_triage_enabled: channel["bot_triage_enabled"] == "true", external: channel["external"] == "true"}}
    end
  end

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

  attr :key, :atom, required: true
  attr :title, :string, required: true
  attr :mark, :atom, default: nil
  attr :disabled, :boolean, required: true

  defp index_entry(%{disabled: true} = assigns) do
    ~H"""
    <span
      id={"index-#{@key}"}
      aria-disabled="true"
      class="flex items-center gap-2 rounded-md px-3 py-1.5 text-sm font-mono text-slate-400 dark:text-slate-500"
    >
      {@title}
    </span>
    """
  end

  defp index_entry(assigns) do
    ~H"""
    <a
      href={"##{@key}"}
      id={"index-#{@key}"}
      class="flex items-center gap-2 rounded-md px-3 py-1.5 text-sm text-slate-500 dark:text-slate-400 hover:bg-slate-100 dark:hover:bg-slate-800 hover:text-slate-900 dark:hover:text-slate-100 focus-visible:bg-slate-100 dark:focus-visible:bg-slate-800 focus-visible:outline-2 focus-visible:outline-indigo-500"
    >
      <span class={@key == :env && "font-mono"}>{@title}</span>
      <span
        :if={@mark == :error}
        id={"index-#{@key}-error"}
        class="ml-auto inline-flex items-center gap-1 text-[11px] font-medium text-red-500 dark:text-red-400"
      >
        <.icon name="pi-warning-circle-fill" class="size-3" />Error
      </span>
      <span
        :if={@mark == :unsaved}
        id={"index-#{@key}-unsaved"}
        class="ml-auto inline-flex items-center gap-1 text-[11px] font-medium text-indigo-500 dark:text-indigo-400"
      >
        <span class="size-1.5 rounded-full bg-indigo-400"></span>Unsaved
      </span>
    </a>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :hint, :string, required: true
  slot :inner_block, required: true

  defp card(assigns) do
    ~H"""
    <section
      id={@id}
      class="rounded-lg border border-slate-200 dark:border-slate-700 bg-slate-50 dark:bg-slate-800 shadow scroll-mt-40"
    >
      <div class="px-6 pt-5 pb-4 border-b border-slate-200 dark:border-slate-700">
        <h3 class={[
          "text-base font-semibold text-slate-900 dark:text-slate-100",
          @id == "env" && "font-mono"
        ]}>
          {@title}
        </h3>
        <p class="mt-0.5 text-xs text-slate-500 dark:text-slate-400 truncate">{@hint}</p>
      </div>
      <div class="p-6 space-y-4">{render_slot(@inner_block)}</div>
    </section>
    """
  end

  attr :changeset, Ecto.Changeset, required: true
  attr :field, :atom, required: true
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :type, :string, default: "text"
  attr :placeholder, :string, default: nil
  attr :mono, :boolean, default: false
  attr :hint, :string, default: nil
  attr :hint_id, :string, default: nil

  defp text_field(assigns) do
    assigns = assign(assigns, :error, assigns.changeset.action && assigns.changeset.errors[assigns.field])

    ~H"""
    <div class="min-w-0">
      <label for={"#{@id}-input"} class="block text-sm font-medium text-slate-900 dark:text-slate-100">{@label}</label>
      <input
        type={@type}
        name={"project[#{@field}]"}
        id={"#{@id}-input"}
        form="project-form"
        value={field_value(@changeset, @field)}
        placeholder={@placeholder}
        aria-invalid={@error && "true"}
        aria-describedby={@error && "#{@id}-error"}
        class={[
          "mt-1 block w-full rounded-md border bg-white dark:bg-slate-900 px-3 py-2 text-sm text-slate-900 dark:text-slate-100 shadow-sm placeholder:text-slate-400 dark:placeholder:text-slate-500 focus:outline-none focus:ring-2 focus:ring-indigo-500",
          @mono && "font-mono",
          @error && "border-red-500 dark:border-red-500/80",
          !@error && "border-slate-200 dark:border-slate-700"
        ]}
      />
      <p :if={@hint} id={@hint_id} class="mt-1 text-xs text-slate-500 dark:text-slate-400">{@hint}</p>
      <p :if={@error} id={"#{@id}-error"} class="mt-1 text-xs text-red-600 dark:text-red-400">
        {elem(@error, 0)}
      </p>
    </div>
    """
  end

  attr :platform, :atom, required: true
  attr :index, :integer, required: true
  attr :changeset, :any, required: true

  defp platform_fields(assigns) do
    settings =
      Enum.find(Ecto.Changeset.get_field(assigns.changeset, :platform_settings), &(&1.platform == assigns.platform)) ||
        %PlatformSettings{platform: assigns.platform}

    errors =
      case assigns.changeset.changes do
        %{platform_settings: changes} ->
          for %{valid?: false} = change <- changes,
              Ecto.Changeset.get_field(change, :platform) == assigns.platform,
              {field, {message, _opts}} <- change.errors,
              do: "#{Phoenix.Naming.humanize(field)} #{message}"

        %{} ->
          []
      end

    assigns =
      assigns
      |> assign(:settings, settings)
      |> assign(:errors, errors)
      |> assign(:name, "project[platform_settings][#{assigns.index}]")
      |> assign(:label, if(assigns.platform == :ios, do: "iOS", else: "Android"))
      |> assign(:env, Enum.map_join(settings.env, "\n", fn {name, value} -> "#{name}=#{value}" end))

    ~H"""
    <fieldset
      id={"project-platform-#{@platform}"}
      class="rounded-md border border-slate-200 dark:border-slate-700 p-3 space-y-2 min-w-0"
    >
      <legend class="px-1 text-sm font-medium text-slate-900 dark:text-slate-100">{@label}</legend>
      <input type="hidden" name={"#{@name}[platform]"} value={@platform} form="project-form" />
      <div class="grid grid-cols-2 gap-2">
        <label class="text-xs text-slate-500 dark:text-slate-400">
          Setup script
          <input
            type="text"
            name={"#{@name}[setup_script]"}
            id={"project-#{@platform}-setup-script-input"}
            form="project-form"
            value={@settings.setup_script}
            class="mt-1 block w-full rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 px-2.5 py-1.5 font-mono text-sm text-slate-900 dark:text-slate-100"
          />
        </label>
        <label class="text-xs text-slate-500 dark:text-slate-400">
          Toolchain command
          <input
            type="text"
            name={"#{@name}[toolchain_command]"}
            id={"project-#{@platform}-toolchain-command-input"}
            form="project-form"
            value={@settings.toolchain_command}
            class="mt-1 block w-full rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 px-2.5 py-1.5 font-mono text-sm text-slate-900 dark:text-slate-100"
          />
        </label>
        <label class="col-span-2 text-xs text-slate-500 dark:text-slate-400">
          CI command
          <input
            type="text"
            name={"#{@name}[ci_command]"}
            id={"project-#{@platform}-ci-command-input"}
            form="project-form"
            value={@settings.ci_command}
            class="mt-1 block w-full rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 px-2.5 py-1.5 font-mono text-sm text-slate-900 dark:text-slate-100"
          />
        </label>
        <label class="text-xs text-slate-500 dark:text-slate-400">
          CI timeout, minutes
          <input
            type="number"
            min="1"
            name={"#{@name}[ci_timeout_minutes]"}
            id={"project-#{@platform}-ci-timeout-input"}
            form="project-form"
            value={@settings.ci_timeout_minutes}
            class="mt-1 block w-full rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 px-2.5 py-1.5 text-sm text-slate-900 dark:text-slate-100"
          />
        </label>
        <label class="text-xs text-slate-500 dark:text-slate-400">
          CPUs
          <input
            type="number"
            min="1"
            name={"#{@name}[reserved_cpus]"}
            id={"project-#{@platform}-cpus-input"}
            form="project-form"
            value={@settings.reserved_cpus}
            class="mt-1 block w-full rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 px-2.5 py-1.5 text-sm text-slate-900 dark:text-slate-100"
          />
        </label>
        <label class="text-xs text-slate-500 dark:text-slate-400">
          Memory, GB
          <input
            type="number"
            min="1"
            name={"#{@name}[reserved_memory_gb]"}
            id={"project-#{@platform}-memory-input"}
            form="project-form"
            value={@settings.reserved_memory_gb}
            class="mt-1 block w-full rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 px-2.5 py-1.5 text-sm text-slate-900 dark:text-slate-100"
          />
        </label>
        <label class="col-span-2 text-xs text-slate-500 dark:text-slate-400">
          Sandbox env, one NAME=value to a line <textarea
            name={"#{@name}[env]"}
            id={"project-#{@platform}-env-input"}
            form="project-form"
            rows="2"
            placeholder={
              if @platform == :ios,
                do: "DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer",
                else: "ANDROID_HOME=/opt/rail/android"
            }
            class="mt-1 block w-full rounded-md border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 px-2.5 py-1.5 font-mono text-sm text-slate-900 dark:text-slate-100"
          >{@env}</textarea>
        </label>
      </div>
      <p class="text-xs text-slate-500 dark:text-slate-400">
        The toolchain command runs on each Mac host in a copy of the default branch each time it moves, to build the cache a task's {@label} work starts from.
        The setup script runs once per task on the Mac, and CI runs there on every commit, beside the other platforms', with this env.
      </p>
      <p
        :for={{error, i} <- Enum.with_index(@errors)}
        id={"project-#{@platform}-error-#{i}"}
        class="text-xs text-red-600 dark:text-red-400"
      >
        {error}
      </p>
    </fieldset>
    """
  end
end
