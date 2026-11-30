defmodule Rail.Pipeline.Utils.TaskAttachments do
  @moduledoc """
  The pictures a person sends an agent, kept in the task's `attachments` folder for the agent to open with Read, each
  under a fresh name so the file a message points at is never another's.
  """

  import Rail.Pipeline.Utils.WriteScratchFile

  alias Rail.Pipeline.Schemas.Task

  # What Claude Code's Read tool shows as a picture, by the name's own extension.
  @image_extensions [".png", ".jpg", ".jpeg", ".gif", ".webp"]
  # The only names a picture is stored under, so a name handed back never reaches outside the folder.
  @attachment_name ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(png|jpg|jpeg|gif|webp)\z/

  @doc """
  Returns `:ok` when every `%{name:, data:}` in `images` is named as a picture, or `{:error, :not_an_image}`.
  """
  def validate_images(images) do
    if Enum.all?(images, &(String.downcase(Path.extname(&1.name)) in @image_extensions)),
      do: :ok,
      else: {:error, :not_an_image}
  end

  @doc """
  Writes each of `images` into `task`'s attachments folder and returns `%{file:, path:}` for each, in order.
  """
  def save_attachments(%Task{} = task, images) do
    for %{name: name, data: data} <- images do
      file = "#{Ecto.UUID.generate()}#{String.downcase(Path.extname(name))}"
      path = attachment_path(task, file)
      :ok = write_scratch_file(path, data)
      %{file: file, path: path}
    end
  end

  @doc """
  Finds the pictures an earlier save kept under `files`, as `{:ok, [%{file:, path:}]}`, or
  `{:error, :attachment_not_found}` when any is missing or is no name a save writes.
  """
  def find_attachments(%Task{} = task, files) do
    kept =
      for file <- files,
          Regex.match?(@attachment_name, file),
          path = attachment_path(task, file),
          File.regular?(path),
          do: %{file: file, path: path}

    if length(kept) == length(files), do: {:ok, kept}, else: {:error, :attachment_not_found}
  end

  defp attachment_path(%Task{scratch_path: scratch_path}, file), do: Path.join([scratch_path, "attachments", file])
end
