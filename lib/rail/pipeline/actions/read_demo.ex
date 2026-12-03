defmodule Rail.Pipeline.Actions.ReadDemo do
  @moduledoc """
  Reads what a demo run said it filmed. A take whose recorder has not saved a write-up yet reads as no demo at all,
  which is also what the panel shows before the first run has finished.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Returns the `%Demo{}` `task`'s run saved for `platform`, web's by default, or `nil` when it saved none.
  """
  def read_demo(%Task{id: task_id}, platform \\ nil) do
    platform = if platform in [:ios, :android], do: platform, else: :web

    Repo.one(from(d in Demo, where: d.task_id == ^task_id and d.platform == ^platform and not is_nil(d.summary)))
  end
end
