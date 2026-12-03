defmodule Rail.Pipeline.Actions.SaveDemoCut do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Records a cut at `at_ms` on the clock of `task`'s take on `platform`. Returns `{:ok, demo}`.
  """
  def save_demo_cut(%Task{id: task_id}, platform, at_ms) when is_integer(at_ms) do
    platform = if platform in [:ios, :android], do: platform, else: :web

    Repo.insert(%Demo{task_id: task_id, platform: platform, cuts: [at_ms]},
      on_conflict: [push: [cuts: at_ms], set: [updated_at: DateTime.utc_now()]],
      conflict_target: [:task_id, :platform],
      returning: true
    )
  end
end
