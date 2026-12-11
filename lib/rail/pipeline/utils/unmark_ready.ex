defmodule Rail.Pipeline.Utils.UnmarkReady do
  @moduledoc """
  Takes a teammate's ready mark off a task when a person asks it for more: the task leaves the review queue until
  someone marks it again.
  """

  import Ecto.Query
  import Rail.Pipeline.Utils.BroadcastPipelineChanged

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Clears `task`'s ready mark as the database holds it, whatever the struct says, and says so when there was one.
  Returns `:ok`.
  """
  def unmark_ready(%Task{id: id} = task) do
    {count, _rows} =
      Repo.update_all(from(t in Task, where: t.id == ^id and not is_nil(t.marked_ready_at)),
        set: [marked_ready_at: nil, marked_ready_by_id: nil, updated_at: DateTime.utc_now()]
      )

    if count > 0, do: broadcast_pipeline_changed(task)
    :ok
  end
end
