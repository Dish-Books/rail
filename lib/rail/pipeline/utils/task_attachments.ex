defmodule Rail.Pipeline.Utils.TaskAttachments do
  @moduledoc """
  The pictures a person sends an agent, kept as objects in Rail's bucket and read by the agent at its task's
  `attachments` folder, each under a fresh name so the file a message points at is never another's.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Schemas.TaskAttachment
  alias Rail.Repo
  alias Rail.Storage

  @image_extensions [".png", ".jpg", ".jpeg", ".gif", ".webp"]

  @doc """
  Returns `:ok` when every `%{name:, data:}` in `images` is named as a picture, or `{:error, :not_an_image}`.
  """
  def validate_images(images) do
    if Enum.all?(images, &(String.downcase(Path.extname(&1.name)) in @image_extensions)),
      do: :ok,
      else: {:error, :not_an_image}
  end

  @doc """
  Keeps each of `images` for `task`'s agents and returns `%{file:, path:}` for each, in order, `path` being where the
  agent reads it.
  """
  def save_attachments(%Task{} = task, images) do
    for %{name: name, data: data} <- images do
      file = "#{Ecto.UUID.generate()}#{String.downcase(Path.extname(name))}"
      :ok = Storage.put_object(TaskAttachment.object_key(task.id, file), TaskAttachment.content_type(file), data)
      Repo.insert!(%TaskAttachment{task_id: task.id, project_id: task.project_id, name: file})
      %{file: file, path: attachment_path(task, file)}
    end
  end

  @doc """
  Finds the pictures an earlier save kept under `files`, as `{:ok, [%{file:, path:}]}`, or
  `{:error, :attachment_not_found}` when any is not one `task` keeps.
  """
  def find_attachments(%Task{id: task_id, project_id: project_id} = task, files) do
    kept =
      MapSet.new(
        Repo.all(
          from a in TaskAttachment,
            where: a.task_id == ^task_id and a.project_id == ^project_id and a.name in ^files,
            select: a.name
        )
      )

    if Enum.all?(files, &MapSet.member?(kept, &1)),
      do: {:ok, Enum.map(files, &%{file: &1, path: attachment_path(task, &1)})},
      else: {:error, :attachment_not_found}
  end

  defp attachment_path(%Task{scratch_path: scratch_path}, file), do: Path.join([scratch_path, "attachments", file])
end
