defmodule Rail.ChatImages do
  @moduledoc """
  The pictures a person sends an agent in an issue's, a conversation's or a thread's chat, kept in Rail's bucket under
  `chats/<kind>/<id>/` and written into the record's scratch folder for each pass, each under a fresh name so a line
  never points at another's file.
  """

  alias Rail.Storage

  @kinds [:issue, :support, :triage]
  @extensions [".png", ".jpg", ".jpeg", ".gif", ".webp"]
  @name ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(png|jpg|jpeg|gif|webp)\z/

  @doc """
  Keeps each `%{name:, data:}` picture of the `kind` chat of record `id` and returns `{:ok, files}`, the names it kept
  in order, or `{:error, :not_an_image}`, keeping none, when any is not named as a picture.
  """
  def save(kind, id, images) when kind in @kinds and is_binary(id) do
    if Enum.all?(images, &(String.downcase(Path.extname(&1.name)) in @extensions)) do
      files =
        for %{name: name, data: data} <- images do
          file = "#{Ecto.UUID.generate()}#{String.downcase(Path.extname(name))}"
          :ok = Storage.put_object(key(kind, id, file), content_type(file), data)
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
  Writes each of `files` the `kind` chat of record `id` kept into `scratch_path`'s chat folder for a pass to read,
  fetching from the bucket only those not there yet. A picture the bucket no longer has is left out.
  """
  def write_folder(kind, id, scratch_path, files) when kind in @kinds and is_binary(id) do
    File.mkdir_p!(folder(scratch_path))

    for file <- files,
        Regex.match?(@name, file),
        path = Path.join(folder(scratch_path), file),
        not File.regular?(path),
        {:ok, _content_type, data} <- [Storage.get_object(key(kind, id, file))],
        do: File.write!(path, data)

    :ok
  end

  @doc """
  The picture the `kind` chat of record `id` kept under `name`, as `{:ok, content_type, body}`, or `:error` when the
  name is not one a save writes or the bucket has no such picture.
  """
  def find(kind, id, name) when kind in @kinds and is_binary(id) do
    with true <- is_binary(name) and Regex.match?(@name, name),
         {:ok, _stored_as, body} <- Storage.get_object(key(kind, id, name)) do
      {:ok, content_type(name), body}
    else
      _missing -> :error
    end
  end

  defp folder(scratch_path), do: Path.join(scratch_path, "chat-images")

  defp key(kind, id, file), do: "chats/#{kind}/#{id}/#{file}"

  defp content_type(file) do
    case String.trim_leading(Path.extname(file), ".") do
      "jpg" -> "image/jpeg"
      extension -> "image/#{extension}"
    end
  end
end
