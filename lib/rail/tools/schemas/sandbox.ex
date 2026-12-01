defmodule Rail.Tools.Schemas.Sandbox do
  @moduledoc """
  A task's sandbox: its claim in Rail's cluster, which outlives any one pod, and the pod `rail-runner` runs in while
  the task has work. Every command the task runs is an `OsProcess` under it.

  A `:pass` sandbox is a triage, support, issue chat or curator pass's: one pod, for one agent run, owned by no task,
  working on the checkout of the default branch its project's image carries. It has its project, the account it runs
  on and the hash of the token its MCP calls carry, and it ends with the pass.

  `:starting` has a pod whose runner has not yet said hello and checked the task out; `:running` has one that has;
  `:stopped` has none, its claim kept for the next; `:ended` has neither.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools.Schemas.Backend

  @statuses [:starting, :running, :stopped, :ended]
  @kinds [:task, :pass]

  @primary_key {:id, UXID, autogenerate: true, prefix: "sbx"}
  schema "sandboxes" do
    field :kind, Ecto.Enum, values: @kinds, default: :task
    # The project's image, as it was when the sandbox was made.
    field :image, :string
    # Its claim's name, which its pod's name starts with; a pass has none.
    field :volume, :string
    field :status, Ecto.Enum, values: @statuses
    # Its pod's name while it has one.
    field :container_id, :string
    field :token_hash, :binary, redact: true
    field :runner_version, :string
    # What its pod last said, for a person: why it waits for room, or why it failed.
    field :note, :string
    field :started_at, :utc_datetime_usec
    field :connected_at, :utc_datetime_usec
    field :ready_at, :utc_datetime_usec
    field :stopped_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    belongs_to :task, Task
    # A pass's: what no task carries for it.
    belongs_to :project, Project
    belongs_to :backend, Backend
    field :mcp_token_hash, :binary, redact: true

    timestamps()
  end

  @cast_fields [
    :image,
    :volume,
    :status,
    :container_id,
    :token_hash,
    :runner_version,
    :note,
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

  @doc "Builds a new pass's sandbox: the hash of its MCP token is set once, here."
  def pass_changeset(sandbox, attrs) do
    sandbox
    |> cast(attrs, [:mcp_token_hash | @cast_fields])
    |> put_change(:kind, :pass)
    |> common_validations()
  end

  @doc "True while it has a pod."
  def live?(%__MODULE__{status: status}), do: status in [:starting, :running]

  # A task's pod keeps its checkout on a claim; a pass's holds nothing past its one run.
  defp common_validations(changeset) do
    {owner, disk} =
      if get_field(changeset, :kind) == :pass, do: {[:project_id, :backend_id], []}, else: {[:task_id], [:volume]}

    changeset
    |> validate_required(owner ++ [:image, :status] ++ disk)
    |> unique_constraint(:task_id, name: :sandboxes_task_id_index)
  end
end
