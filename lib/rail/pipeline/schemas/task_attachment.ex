defmodule Rail.Pipeline.Schemas.TaskAttachment do
  @moduledoc """
  A picture a person sent an agent on a task, under the fresh `name` it is kept as in Rail's bucket.
  """
  use Rail.Schema

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project

  @name ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(png|jpg|jpeg|gif|webp)\z/

  @primary_key {:id, UXID, autogenerate: true, prefix: "tat"}
  schema "task_attachments" do
    field :name, :string

    belongs_to :project, Project
    belongs_to :task, Task

    timestamps(updated_at: false)
  end

  @doc "The media type a picture kept under `name` is served as, or `nil` when `name` is not one a save writes."
  def content_type(name) when is_binary(name) do
    case Regex.run(@name, name) do
      [_name, "jpg"] -> "image/jpeg"
      [_name, extension] -> "image/#{extension}"
      nil -> nil
    end
  end

  @doc "The bucket key of `task_id`'s picture `name`."
  def object_key(task_id, name), do: "tasks/#{task_id}/attachments/#{name}"
end
