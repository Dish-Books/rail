defmodule Rail.Roles.Schemas.Role do
  @moduledoc """
  Schema for an agent role configured within a project.
  """
  use Rail.Schema

  alias Rail.Projects.Schemas.Project
  alias Rail.Tools.Schemas.Backend

  @canonical_stages [
    # Writes the ticket, the design and the plan itself.
    :plan,
    :engineer,
    # The agents that check a round once it is pushed, each a run of its own: QA and the code reviewer report,
    # QA also shoots each affected screen, and the demo recorder records when the plan asks.
    :qa,
    :review,
    :demo,
    # The review agent: turns the reports into findings and writes the next round's plan.
    :review_lead,
    # Reads Slack threads rather than working a task, so no task ever enters it.
    :triage,
    # Distills what finished tasks taught and curates the rules daily; no task enters it either.
    :curator
  ]

  # Phosphor classes are emitted by the Tailwind plugin only for names it finds as
  # literals in scanned source, so an icon that lives solely in the database would
  # render as an empty span. Keep in sync with the `@source inline(...)` safelist in
  # assets/css/app.css.
  @icon_names [
    "pi-arrows-split",
    "pi-book-open",
    "pi-brain",
    "pi-bug",
    "pi-chat-text-fill",
    "pi-check-square-fill",
    "pi-clipboard-text",
    "pi-code",
    "pi-compass-tool",
    "pi-cube",
    "pi-detective",
    "pi-eye",
    "pi-flask",
    "pi-gear",
    "pi-globe-hemisphere-west",
    "pi-lightbulb",
    "pi-magnifying-glass",
    "pi-paint-brush",
    "pi-palette",
    "pi-pen-nib",
    "pi-robot",
    "pi-rocket-launch",
    "pi-ruler",
    "pi-seal-check-fill",
    "pi-shield-check",
    "pi-terminal-window",
    "pi-test-tube",
    "pi-users-three",
    "pi-video-camera",
    "pi-wrench"
  ]
  @default_icon_name "pi-robot"

  @reasoning_efforts [:low, :medium, :high]

  @primary_key {:id, UXID, autogenerate: true, prefix: "rol"}
  schema "roles" do
    field :stage, Ecto.Enum, values: @canonical_stages
    # The custom stage of a workflow's file this role works, by its name, in place of a stage; never cast.
    field :custom_stage, :string
    field :name, :string
    field :description, :string
    field :icon_name, :string, default: @default_icon_name
    field :model, :string
    # The CLI the model runs on; the account is picked per conversation, never fixed on the role.
    field :cli, Ecto.Enum, values: Backend.names()
    field :reasoning_effort, Ecto.Enum, values: @reasoning_efforts
    field :system_prompt, :string
    # Set by Roles.get_role/1 and Roles.list_roles/1: the repo file the prompt was read from.
    field :prompt_path, :string, virtual: true
    field :max_concurrent, :integer, default: 1
    field :position, :integer, default: 0
    field :mcp_tools, {:array, :string}, default: []
    # What each of its agent turns, and the checkout setups its runs start, asks its pod for while it runs.
    field :reserved_cpus, Rail.Types.Cpus, default: 1
    # What its pod asks the cluster for in memory, in GB.
    field :reserved_memory_gb, :integer, default: 4

    belongs_to :project, Project

    timestamps()
  end

  @cast_fields [
    :cli,
    :description,
    :icon_name,
    :max_concurrent,
    :mcp_tools,
    :model,
    :name,
    :position,
    :project_id,
    :reasoning_effort,
    :reserved_cpus,
    :reserved_memory_gb,
    :stage,
    :system_prompt
  ]

  @required_fields [
    :project_id,
    :name,
    :model,
    :system_prompt,
    :cli,
    :icon_name,
    :max_concurrent,
    :position,
    :reserved_cpus,
    :reserved_memory_gb
  ]

  @doc "Returns the list of canonical pipeline stages for agent roles."
  def canonical_stages, do: @canonical_stages

  @doc """
  Builds a changeset for a role. Its CPUs and memory are what a pod its turn starts asks the cluster for.
  """
  def changeset(role, attrs) do
    role
    |> cast(attrs, @cast_fields)
    |> validate_required(@required_fields)
    |> validate_inclusion(:icon_name, @icon_names)
    |> validate_number(:max_concurrent, greater_than_or_equal_to: 1)
    |> validate_number(:position, greater_than_or_equal_to: 0)
    |> validate_number(:reserved_cpus, greater_than: 0)
    |> validate_number(:reserved_memory_gb, greater_than: 0)
    |> validate_quarters()
    |> unique_constraint(:stage, name: :roles_project_id_stage_index)
    |> foreign_key_constraint(:project_id)
  end

  # Quarters add up exactly as floats, so a pod's request never drifts.
  defp validate_quarters(changeset) do
    validate_change(changeset, :reserved_cpus, fn :reserved_cpus, cpus ->
      if cpus * 4 == trunc(cpus * 4), do: [], else: [reserved_cpus: "must be in quarters of a CPU, like 0.25, 0.5 or 1.5"]
    end)
  end
end
