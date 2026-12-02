defmodule Rail.Pipeline.Utils.ReadTextHead do
  @moduledoc false

  @doc """
  Reads up to `limit` bytes of `data` as `{:text, text, truncated?}` when they
  are UTF-8 with no NUL in them, or `:binary` when they are not.
  """
  def read_text_head(data, limit) when is_binary(data) do
    truncated = byte_size(data) > limit

    case :unicode.characters_to_binary(binary_part(data, 0, min(byte_size(data), limit))) do
      text when is_binary(text) -> text(text, truncated)
      {:incomplete, text, _cut} when truncated -> text(text, truncated)
      _not_utf8 -> :binary
    end
  end

  defp text(text, truncated) do
    if String.contains?(text, <<0>>), do: :binary, else: {:text, text, truncated}
  end
end
