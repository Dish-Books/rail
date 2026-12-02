defmodule Rail.Tools.Utils.IdleSandbox do
  @moduledoc false

  import Ecto.Query

  alias Rail.Repo
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  @doc """
  Whether `sandbox` has run nothing for `Rail.sandbox_idle_seconds/0` as of `now`: no command of its own waits, starts
  or runs, and its last one ended, or its pod started, at least that long ago.
  """
  def idle_sandbox?(%Sandbox{id: id} = sandbox, now \\ DateTime.utc_now()) do
    {live, last_ended} =
      Repo.one(
        from p in OsProcess,
          where: p.sandbox_id == ^id,
          select: {p.id |> count() |> filter(p.status in [:waiting_for_resources, :starting, :running]), max(p.ended_at)}
      )

    since =
      [last_ended, sandbox.ready_at, sandbox.started_at] |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> now end)

    live == 0 and DateTime.diff(now, since, :second) >= Rail.sandbox_idle_seconds()
  end
end
