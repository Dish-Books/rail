defmodule Rail.Tools.Schemas.Sandbox do
  @moduledoc """
  A task's sandbox: its disk, which outlives any one container, and the container `rail-runner` runs in while the task
  has work. Every command the task runs is an `OsProcess` under it.

  A `:pass` sandbox is a triage, support, issue chat or curator pass's: one container, for one agent run, owned by no
  task. It has its project, the account it runs on, where its checkout of the default branch goes (or none) and the
  hash of the token its MCP calls carry, and it ends with the pass.

  `:starting` has a container whose runner has not yet said hello and checked the task out; `:running` has one that
  has; `:stopped` has none, its disk kept for the next; `:ended` has neither.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.SandboxHost

  @statuses [:starting, :running, :stopped, :ended]
  @kinds [:task, :pass]
  @engines [:docker, :mac]
  @platforms [:web, :ios, :android]

  @primary_key {:id, UXID, autogenerate: true, prefix: "sbx"}
  schema "sandboxes" do
    field :kind, Ecto.Enum, values: @kinds, default: :task
    field :engine, Ecto.Enum, values: @engines
    field :platform, Ecto.Enum, values: @platforms, default: :web
    # Docker's only: a Mac sandbox runs on the Mac itself, with the project's cache. A project's own image is pinned by
    # its digest when the sandbox is made, so a task keeps one toolchain for life.
    field :image, :string
    # Whether `image` is the project's own, which carries its toolchains: no shared toolchain volume is mounted, and
    # Rail's own MISE_*_DIR settings don't reach its commands.
    field :project_image, :boolean, default: false
    # Where the task's checkout lives between containers: a Docker volume's name, or the Mac user's home.
    field :volume, :string
    field :status, Ecto.Enum, values: @statuses
    field :container_id, :string
    field :token_hash, :binary, redact: true
    field :runner_version, :string
    field :started_at, :utc_datetime_usec
    field :connected_at, :utc_datetime_usec
    field :ready_at, :utc_datetime_usec
    field :stopped_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    belongs_to :task, Task
    # A pass's: what no task carries for it.
    belongs_to :project, Project
    belongs_to :backend, Backend
    field :checkout_path, :string
    field :mcp_token_hash, :binary, redact: true
    # Where its disk is, for life; nil on Rail's own host.
    belongs_to :host, SandboxHost

    timestamps()
  end

  @cast_fields [
    :host_id,
    :engine,
    :platform,
    :image,
    :project_image,
    :volume,
    :status,
    :container_id,
    :token_hash,
    :runner_version,
    :started_at,
    :connected_at,
    :ready_at,
    :stopped_at,
    :ended_at
  ]

  @doc """
  Builds a changeset; `task_id`, or a pass's `project_id` and `backend_id`, are set from what it belongs to, never
  cast.
  """
  def changeset(sandbox, attrs) do
    sandbox
    |> cast(attrs, @cast_fields)
    |> common_validations()
  end

  @doc "Builds a new pass's sandbox: the checkout it fetches and the hash of its MCP token are set once, here."
  def pass_changeset(sandbox, attrs) do
    sandbox
    |> cast(attrs, @cast_fields ++ [:checkout_path, :mcp_token_hash])
    |> put_change(:kind, :pass)
    |> common_validations()
  end

  @doc "The volume a sandbox keeps its scratch folder on, beside its checkout's: Rail's own scratch is never mounted."
  def scratch_volume(%__MODULE__{volume: volume}), do: "#{volume}-scratch"

  @doc "The volume a Docker sandbox's own Postgres keeps its data on."
  def postgres_volume(%__MODULE__{volume: volume}), do: "#{volume}-postgres"

  @doc """
  Whether `sandbox` can run a command for `platform`: Rail's own host runs web only, and another host what it offers.
  `sandbox` carries its host.
  """
  def hosts?(%__MODULE__{host_id: nil}, platform), do: platform == :web
  def hosts?(%__MODULE__{host: %SandboxHost{platforms: platforms}}, platform), do: platform in platforms

  @doc "True while it has a container."
  def live?(%__MODULE__{status: status}), do: status in [:starting, :running]

  # A task's container keeps its checkout on a volume; a pass's holds its checkout itself, for the one run.
  defp common_validations(changeset) do
    owner = if get_field(changeset, :kind) == :pass, do: [:project_id, :backend_id], else: [:task_id]

    disk =
      case {get_field(changeset, :engine), get_field(changeset, :kind)} do
        {:docker, :task} -> [:image, :volume]
        {:docker, :pass} -> [:image]
        {_mac, _kind} -> []
      end

    changeset
    |> validate_required(owner ++ [:engine, :platform, :status] ++ disk)
    |> unique_constraint([:task_id, :platform], name: :sandboxes_task_id_platform_index)
  end
end
