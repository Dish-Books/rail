defmodule Rail.Pipeline.Actions.SaveQaShot do
  @moduledoc false

  alias Rail.Pipeline.Schemas.QaShot
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Storage

  @doc """
  Keeps `picture`, the JPEG `qa_shot` took on `task`, in Rail's bucket at `file`, its path relative to the QA folder.
  Returns `{:ok, shot}` or the bucket's `{:error, reason}`.
  """
  def save_qa_shot(%Task{id: task_id} = task, file, picture) when is_binary(file) and is_binary(picture) do
    with :ok <- Storage.put_object(Task.qa_picture_key(task, file), "image/jpeg", picture) do
      Repo.insert(%QaShot{task_id: task_id, file: file},
        on_conflict: {:replace, [:updated_at]},
        conflict_target: [:task_id, :file],
        returning: true
      )
    end
  end
end
