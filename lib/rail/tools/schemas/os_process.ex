defmodule Rail.Tools.Schemas.OsProcess do
  @moduledoc """
  Schema for one OS process executing an agent run.

  A run spawns a new OS process for each attempt, each message, and each branch update.
  They are all the same thing: `run_finished/3` settles every one of them the
  same way, from the row the spawn wrote.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Types.EncryptedBinary
  alias Rail.Users.Schemas.User

  @statuses [
    :waiting_for_resources,
    :waiting_for_usage,
    :starting,
    :running,
    :finished,
    :adopted_dead,
    :blocked_on_input,
    :unwatched,
    :failed
  ]

  # An agent's CLI writes NDJSON for its backend to read; a setup script writes
  # plain text for a person to read, and says how it went with its exit status. A `:check` is an engineer's
  # `run_platform_check`, which the agent waits on and which settles nothing of the run.
  @kinds [:agent, :setup, :ci, :check]

  @runtimes [:local, :docker]
  @ended_reasons [:finished, :stopped, :handed_over, :timed_out, :out_of_memory, :killed, :failed_to_start]

  @primary_key {:id, UXID, autogenerate: true, prefix: "proc"}
  schema "os_processes" do
    field :os_pid, :integer
    field :stream_path, :string
    field :status, Ecto.Enum, values: @statuses
    field :started_at, :utc_datetime_usec
    field :mcp_token_hash, :binary, redact: true

    # How far into the stream the run's log has been written, in bytes, always on
    # a line boundary. Whatever follows this process next starts reading here.
    field :stream_offset, :integer, default: 0

    field :kind, Ecto.Enum, values: @kinds, default: :agent
    field :command, :string
    field :exit_code, :integer
    field :deadline_at, :utc_datetime_usec
    # The commit a CI process was run against.
    field :head_sha, :string

    # Where it runs: beside Rail, or in a Docker container of its own that outlives Rail.
    field :runtime, Ecto.Enum, values: @runtimes, default: :local
    field :container_id, :string
    # What it holds while it runs, fixed when it joined the line.
    field :reserved_cpus, Rail.Types.Cpus
    field :reserved_memory_gb, :integer
    # The platform whose sandbox it runs in: the task's sandbox whose host offers it, else a new one.
    field :platform, Ecto.Enum, values: [:web, :ios, :android], default: :web
    field :queued_at, :utc_datetime_usec
    # How to start it, kept until it starts: it carries the turn's MCP token.
    field :launch, EncryptedBinary, redact: true
    field :ended_at, :utc_datetime_usec
    field :ended_reason, Ecto.Enum, values: @ended_reasons
    # What was using the most memory when it was last looked at before being killed for it.
    field :memory_top, {:array, :map}
    belongs_to :stopped_by, User
    # The account an agent turn runs on, stamped when it is placed, so its conversation stays there.
    belongs_to :backend, Backend
    # The task's sandbox it runs in, over the socket; nil beside Rail and for a container of its own from before.
    belongs_to :sandbox, Sandbox

    belongs_to :task, Task
    belongs_to :run, Run

    timestamps()
  end

  @cast_fields [
    :run_id,
    :task_id,
    :os_pid,
    :stream_path,
    :status,
    :started_at,
    :mcp_token_hash,
    :stream_offset,
    :kind,
    :command,
    :exit_code,
    :deadline_at,
    :head_sha,
    :runtime,
    :container_id,
    :reserved_cpus,
    :reserved_memory_gb,
    :platform,
    :queued_at,
    :launch,
    :ended_at,
    :ended_reason,
    :memory_top,
    :stopped_by_id,
    :backend_id,
    :sandbox_id
  ]

  @required_fields [
    :run_id,
    :task_id,
    :stream_path,
    :status,
    :started_at
  ]

  @doc """
  Builds a changeset for a run.
  """
  def changeset(os_process, attrs) do
    os_process
    |> cast(attrs, @cast_fields)
    |> validate_required(@required_fields)
    |> foreign_key_constraint(:run_id)
  end

  def statuses, do: @statuses

  @doc "True for a process running a shell command rather than an agent."
  def command?(%__MODULE__{kind: :agent}), do: false
  def command?(%__MODULE__{}), do: true

  @doc """
  True for a worktree setup that runs beside its run's agent rather than ahead of it: Plan's, which plans while the
  app is set up and drives it once it is. Such a setup is the run's only in name, so neither its place in the line nor
  its exit says anything about the run. An engineer's `run_platform_check` is the same: its agent waits on it. Takes
  the process with its run and the run's role loaded.
  """
  def beside_agent?(%__MODULE__{kind: :check}), do: true
  def beside_agent?(%__MODULE__{kind: :setup, run: %Run{role: %Role{stage: :plan}}}), do: true
  def beside_agent?(%__MODULE__{}), do: false

  @doc "Where a command process records the status it exited with."
  def exit_path(%__MODULE__{stream_path: stream_path}), do: "#{stream_path}.exit"

  @doc """
  How a waiting process is to be started, as it was written when it joined the
  line, or the arguments and token a turn waiting for usage keeps.
  """
  def launch_spec(%__MODULE__{launch: launch}) when is_binary(launch), do: Jason.decode!(launch)

  @doc """
  What `memory_top` holds as a sentence reads it: `cc1plus 1.9 GB (under g++,
  make, kerl, mise), beam.smp 412 MB`, or nil when nothing was seen.
  """
  def describe_memory_top(%__MODULE__{memory_top: [_first | _rest] = top}) do
    Enum.map_join(top, ", ", fn %{"command" => command, "rss_mb" => rss_mb, "under" => under} ->
      size = if rss_mb >= 1024, do: "#{Float.round(rss_mb / 1024, 1)} GB", else: "#{rss_mb} MB"
      if under == [], do: "#{command} #{size}", else: "#{command} #{size} (under #{Enum.join(under, ", ")})"
    end)
  end

  def describe_memory_top(%__MODULE__{}), do: nil

  @doc "True for a process that holds a reservation while it runs."
  def sandboxed?(%__MODULE__{reserved_cpus: cpus}), do: is_number(cpus)

  @doc """
  The CPUs this process lacks against what is `free`, 0 when there are already enough.
  """
  def short_of(%__MODULE__{reserved_cpus: cpus}, %{cpus: free_cpus}), do: max(cpus - free_cpus, 0)

  @doc """
  How long this process has been going, in seconds.

  One process is one turn of an agent, so this is the whole of what a turn cost
  in time. A process still going is measured to now; one that has stopped is
  measured to when it was last written to, which is the moment its exit was
  recorded — there is no separate finish time, and adding one would only restate
  what the row already says.
  """
  def duration_seconds(os_process, now \\ DateTime.utc_now())

  def duration_seconds(%__MODULE__{status: status}, _now) when status in [:waiting_for_resources, :waiting_for_usage],
    do: 0

  def duration_seconds(%__MODULE__{started_at: %DateTime{} = started, status: status}, now)
      when status in [:starting, :running] do
    max(0, DateTime.diff(now, started, :second))
  end

  def duration_seconds(%__MODULE__{started_at: %DateTime{} = started, updated_at: %DateTime{} = ended}, _now) do
    max(0, DateTime.diff(ended, started, :second))
  end

  def duration_seconds(%__MODULE__{}, _now), do: 0

  @doc """
  What every one of a run's processes has cost in time, added up.

  A run outlives the processes carrying it — retries and chat turns each spawn a
  new one — so its own `started_at` says when the latest turn began and nothing
  about the rest. This is the figure a reader means by "how long has the agent
  been on this".
  """
  def total_duration_seconds(os_processes, now \\ DateTime.utc_now()) when is_list(os_processes) do
    Enum.reduce(os_processes, 0, fn os_process, total -> total + duration_seconds(os_process, now) end)
  end
end
