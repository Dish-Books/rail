defmodule Rail.Tools.Workers.SettleSandbox do
  @moduledoc """
  Brings a task's live pod in line with what still runs in it after one of its commands ends: stopped once it has run
  nothing for `Rail.sandbox_idle_seconds/0`, or resized in place to the commands still running. A command's end
  enqueues it at once and again once that long has passed, so a finished task gives its room back in seconds rather
  than at the next minute's reconcile.
  """
  use Oban.Worker, queue: :tools, max_attempts: 1

  import Rail.Tools.Utils.IdleSandbox
  import Rail.Tools.Utils.ResizeSandbox
  import Rail.Tools.Utils.StopSandbox

  alias Rail.Repo
  alias Rail.Tools.Schemas.Sandbox

  @doc "Enqueues settling `sandbox_id` now and once its idle time has passed. Returns `:ok`."
  def enqueue(sandbox_id) when is_binary(sandbox_id) do
    {:ok, _now} = %{sandbox_id: sandbox_id} |> new() |> Oban.insert()
    {:ok, _later} = %{sandbox_id: sandbox_id} |> new(schedule_in: Rail.sandbox_idle_seconds() + 1) |> Oban.insert()
    :ok
  end

  def enqueue(nil), do: :ok

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"sandbox_id" => id}}) do
    case Repo.get(Sandbox, id) do
      %Sandbox{kind: :task, status: status} = sandbox when status in [:starting, :running] ->
        if idle_sandbox?(sandbox), do: stop_sandbox(sandbox), else: resize_sandbox(sandbox)

      _stopped_or_gone ->
        :ok
    end

    :ok
  end
end
