defmodule Rail.Git.Utils.ImageType do
  @moduledoc false

  @types %{
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".gif" => "image/gif",
    ".webp" => "image/webp",
    ".avif" => "image/avif",
    ".bmp" => "image/bmp",
    ".ico" => "image/x-icon"
  }

  @doc """
  The type `path` is served as when it is a picture, by its extension, or `nil`.
  """
  def image_type(path) when is_binary(path), do: Map.get(@types, path |> Path.extname() |> String.downcase())
end
