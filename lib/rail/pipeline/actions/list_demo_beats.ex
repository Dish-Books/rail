defmodule Rail.Pipeline.Actions.ListDemoBeats do
  @moduledoc """
  Every caption a demo's take has stamped so far, in the order they play, so the panel shows the beats land while the
  take is still going.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.DemoBeat
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Lists `task`'s demo beats for `platform`, web's by default, as `%DemoBeat{}`, earliest first. `at_ms` is where each
  plays in the video once one has been encoded, and where it was said until then.
  """
  def list_demo_beats(%Task{id: task_id}, platform \\ nil) do
    platform = if platform in [:ios, :android], do: platform, else: :web

    from(b in DemoBeat,
      where: b.task_id == ^task_id and b.platform == ^platform,
      order_by: [asc: b.recorded_ms, asc: b.inserted_at, asc: b.id]
    )
    |> Repo.all()
    |> Enum.map(&%{&1 | at_ms: &1.video_ms || &1.recorded_ms})
    |> Enum.sort_by(& &1.at_ms)
  end
end
