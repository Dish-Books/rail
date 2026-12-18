defmodule RailWeb.Utils.CalculateDocumentChanges do
  @moduledoc """
  What changed between two versions of a document, line by line, as `build_document_blocks/1` and the sheets make lines.
  """

  @doc """
  Returns `rows` of `{:same, lines}`, `{:removed, line}` and `{:added, line}` in reading order, and the counts removed and added.
  """
  def calculate_document_changes(before, now) do
    {rows, _rest} =
      before
      |> Enum.map(&{&1.kind, &1.text})
      |> List.myers_difference(Enum.map(now, &{&1.kind, &1.text}))
      |> Enum.flat_map_reduce({before, now}, &take/2)

    %{
      rows: rows,
      removed: Enum.count(rows, &match?({:removed, _line}, &1)),
      added: Enum.count(rows, &match?({:added, _line}, &1))
    }
  end

  defp take({:eq, keys}, {before, now}) do
    {same, before} = Enum.split(before, length(keys))
    {[{:same, same}], {before, Enum.drop(now, length(keys))}}
  end

  defp take({:del, keys}, {before, now}) do
    {gone, before} = Enum.split(before, length(keys))
    {Enum.map(gone, &{:removed, &1}), {before, now}}
  end

  defp take({:ins, keys}, {before, now}) do
    {new, now} = Enum.split(now, length(keys))
    {Enum.map(new, &{:added, &1}), {before, now}}
  end
end
