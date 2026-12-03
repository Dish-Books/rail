defmodule Rail.Pipeline.Actions.GetDemo do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  The `%Demo{}` row of `task` on `platform`, web's by default, write-up or not, or nil before its first take.
  """
  def get_demo(%Task{id: task_id}, platform \\ nil) do
    Repo.get_by(Demo, task_id: task_id, platform: if(platform in [:ios, :android], do: platform, else: :web))
  end
end
