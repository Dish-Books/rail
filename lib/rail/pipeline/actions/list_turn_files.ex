defmodule Rail.Pipeline.Actions.ListTurnFiles do
  @moduledoc false

  import Rail.Pipeline.Utils.ScratchFolderFiles

  alias Rail.Pipeline.Schemas.Task

  @doc """
  The files of `task`'s scratch folder an agent turn reads in its pod, as `%{path: path, data: binary, mode: mode}`,
  written from the rows and objects Rail keeps for the task: Rail's own disk is a cache a deploy wipes.
  """
  def list_turn_files(%Task{} = task) do
    Enum.concat([scratch_folder_files(task)])
  end
end
