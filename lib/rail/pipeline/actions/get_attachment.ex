defmodule Rail.Pipeline.Actions.GetAttachment do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Schemas.TaskAttachment
  alias Rail.Repo
  alias Rail.Storage

  @doc """
  The picture a person sent `task`'s agents under `name`, as `{:ok, content_type, body}`, `{:error, :not_found}`, or
  the bucket's `{:error, reason}`.
  """
  def get_attachment(%Task{id: task_id, project_id: project_id}, name) when is_binary(name) do
    kept? =
      Repo.exists?(
        from a in TaskAttachment, where: a.task_id == ^task_id and a.project_id == ^project_id and a.name == ^name
      )

    with content_type when is_binary(content_type) <- TaskAttachment.content_type(name),
         true <- kept?,
         {:ok, _stored_as, body} <- Storage.get_object(TaskAttachment.object_key(task_id, name)) do
      {:ok, content_type, body}
    else
      {:error, reason} -> {:error, reason}
      _not_kept -> {:error, :not_found}
    end
  end
end
