defmodule Rail.Git.Utils.HighlightLines do
  @moduledoc """
  Lines of code as highlighted HTML, one string out for every string in.

  Tree-sitter reads a file, not a line: a heredoc, a multi-line call or an open
  string means nothing on its own, so the lines go through as one block and come
  back split again. A diff's two sides are two blocks, because interleaving what
  was deleted with what replaced it is not code any parser would recognize.

  Nothing here is required to succeed. A language with no parser and a block
  that comes back the wrong length both return `nil`s, and the caller draws the
  plain text it already has.
  """

  require Logger

  @doc """
  Highlights `lines` as the language `path` names.

  Returns a list as long as `lines`, each element the line's HTML or `nil` when
  it could not be highlighted.
  """
  def highlight_lines([], _path), do: []

  def highlight_lines(lines, path) do
    case language(path) do
      language when is_binary(language) -> highlight(lines, language)
      nil -> unhighlighted(lines)
    end
  end

  defp highlight(lines, language) do
    {:ok, html} = lines |> Enum.map_join(&(&1 <> "\n")) |> Lumis.highlight(formatter: {:html_linked, language: language})

    split(html, lines)
  rescue
    error ->
      Logger.warning("Could not highlight #{language}: #{Exception.message(error)}")

      unhighlighted(lines)
  end

  defp split(html, lines) do
    [_opening | highlighted] = String.split(html, ~r/<span class="l-line"[^>]*>/)
    highlighted = Enum.map(highlighted, &String.replace(&1, ~r|</span>\n?(?:</code></pre>)?\z|, ""))

    if length(highlighted) == length(lines), do: highlighted, else: unhighlighted(lines)
  end

  defp unhighlighted(lines), do: Enum.map(lines, fn _line -> nil end)

  defp language(path) do
    case Lumis.Languages.guess(path) do
      "plaintext" -> nil
      language -> language
    end
  end
end
