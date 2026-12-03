defmodule Rail.Pipeline.Actions.StartDemoTake do
  @moduledoc """
  Starts a demo's take on one platform, throwing away the last take's captions and cuts. A browser take also drops
  the last write-up and video, since its recording starts over, and a device's take keeps the moment it started.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.DemoBeat
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Workers.DeleteObjects
  alias Rail.Repo

  @doc """
  Starts `task`'s take on `platform`, the device's started at `started_at`. Returns `{:ok, demo}`.
  """
  def start_demo_take(%Task{id: task_id}, platform, started_at \\ nil) do
    platform = if platform in [:ios, :android], do: platform, else: :web
    earlier = Repo.get_by(Demo, task_id: task_id, platform: platform)

    replaced =
      if platform == :web,
        do: [:cuts, :take_started_at, :title, :summary, :not_shown, :commit, :video, :updated_at],
        else: [:cuts, :take_started_at, :updated_at]

    {:ok, demo} =
      Repo.transaction(fn ->
        Repo.delete_all(from(b in DemoBeat, where: b.task_id == ^task_id and b.platform == ^platform))

        Repo.insert!(%Demo{task_id: task_id, platform: platform, cuts: [], take_started_at: started_at},
          on_conflict: {:replace, replaced},
          conflict_target: [:task_id, :platform],
          returning: true
        )
      end)

    if platform == :web and match?(%Demo{video: "" <> _key}, earlier),
      do: {:ok, _job} = %{prefixes: [earlier.video]} |> DeleteObjects.new() |> Oban.insert()

    {:ok, demo}
  end
end
