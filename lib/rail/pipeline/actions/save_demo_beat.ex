defmodule Rail.Pipeline.Actions.SaveDemoBeat do
  @moduledoc false

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DemoBeat
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Records a caption of `task`'s take on `platform`, `attrs` holding its `recorded_ms`, `text` and `criterion`.
  Returns `{:ok, beat}` or `{:error, changeset}`.
  """
  def save_demo_beat(%Task{id: task_id} = task, platform, attrs) do
    platform = if platform in [:ios, :android], do: platform, else: :web

    with {:ok, beat} <- %DemoBeat{task_id: task_id, platform: platform} |> DemoBeat.changeset(attrs) |> Repo.insert() do
      Pipeline.broadcast_output_saved(task)
      {:ok, beat}
    end
  end
end
