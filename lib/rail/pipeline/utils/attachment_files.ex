defmodule Rail.Pipeline.Utils.AttachmentFiles do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Schemas.TaskAttachment
  alias Rail.Repo

  @doc """
  The pictures people sent `task`'s agents, as turn files at `attachments/<name>` naming their objects in Rail's
  bucket.
  """
  def attachment_files(%Task{id: task_id, project_id: project_id, scratch_path: scratch_path}) do
    names =
      Repo.all(
        from a in TaskAttachment,
          where: a.task_id == ^task_id and a.project_id == ^project_id,
          order_by: [a.inserted_at, a.id],
          select: a.name
      )

    for name <- names,
        do: %{
          path: Path.join([scratch_path, "attachments", name]),
          object: TaskAttachment.object_key(task_id, name),
          mode: 0o644
        }
  end
end
