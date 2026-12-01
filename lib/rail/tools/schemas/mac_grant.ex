defmodule Rail.Tools.Schemas.MacGrant do
  @moduledoc """
  A Mac lent to a task: its iOS Simulator and Android emulator, reached over SSH as the task's own macOS user, which
  Rail tunnels from the task's pod to the Mac's sshd. Each grant has a certificate of its own, valid until
  `expires_at`; it ends sooner when it is released, with the agent turn or command that took it, or by the agent.
  A Mac lends itself to one task at a time.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.SandboxHost

  @primary_key {:id, UXID, autogenerate: true, prefix: "mgr"}
  schema "mac_grants" do
    belongs_to :task, Task
    belongs_to :os_process, OsProcess
    belongs_to :host, SandboxHost
    # The task's sandbox, whose id names its user on the Mac.
    field :sandbox_id, :string
    field :mac_user, :string
    field :serial, :integer
    field :expires_at, :utc_datetime_usec
    field :released_at, :utc_datetime_usec

    timestamps()
  end

  @doc "A grant being made: what it is for is set from those, never cast."
  def changeset(grant, attrs) do
    grant
    |> cast(attrs, [:mac_user, :serial, :expires_at, :released_at])
    |> validate_required([:task_id, :host_id, :sandbox_id, :serial, :expires_at])
    |> unique_constraint(:host_id, name: :mac_grants_live_host_index)
  end

  @doc "True while it lets its task in: not released and not past its certificate."
  def live?(grant, now \\ DateTime.utc_now())
  def live?(%__MODULE__{released_at: nil, expires_at: expires_at}, now), do: DateTime.after?(expires_at, now)
  def live?(%__MODULE__{}, _now), do: false
end
