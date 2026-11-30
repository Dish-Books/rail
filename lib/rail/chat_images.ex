defmodule Rail.ChatImages do
  @moduledoc """
  The pictures a person sends an agent in an issue's, a conversation's or a thread's chat, kept in the record's
  scratch folder for the agent to open, each under a fresh name so a line never points at another's file.
  """

  # What Claude Code's Read tool shows as a picture, by the name's own extension.
  @extensions [".png", ".jpg", ".jpeg", ".gif", ".webp"]
  # The only names a save writes, so a name from a URL never reaches outside the folder.
  @name ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(png|jpg|jpeg|gif|webp)\z/

  @doc """
  The folder under `scratch_path` the chat's pictures live in. No pass clears it, so a picture stays with its line.
  """
  def folder(scratch_path), do: Path.join(scratch_path, "chat-images")

  @doc """
  Writes each `%{name:, data:}` picture into `scratch_path`'s chat folder and returns `{:ok, files}`, the names it
  wrote in order, or `{:error, :not_an_image}`, writing none, when any is not named as a picture.
  """
  def save(scratch_path, images) do
    if Enum.all?(images, &(String.downcase(Path.extname(&1.name)) in @extensions)) do
      files =
        for %{name: name, data: data} <- images do
          file = "#{Ecto.UUID.generate()}#{String.downcase(Path.extname(name))}"
          File.mkdir_p!(folder(scratch_path))
          File.write!(Path.join(folder(scratch_path), file), data)
          file
        end

      {:ok, files}
    else
      {:error, :not_an_image}
    end
  end

  @doc """
  A person's line as a pass's chat.md shows it: the words, then a line naming each picture's path for the agent to open.
  """
  def calculate_body(scratch_path, text, files) do
    attached = Enum.map_join(files, "\n", &"Image attached: #{Path.join(folder(scratch_path), &1)}")
    [text, attached] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("\n\n")
  end

  @doc """
  Finds the picture a save wrote under `name` as `{:ok, path, content_type}`, or `:error` when the name is not one a
  save writes or there is no such file.
  """
  def find(scratch_path, name) do
    with [_name, extension] <- Regex.run(@name, name),
         path = Path.join(folder(scratch_path), name),
         true <- File.regular?(path) do
      {:ok, path, if(extension == "jpg", do: "image/jpeg", else: "image/#{extension}")}
    else
      _missing -> :error
    end
  end
end
