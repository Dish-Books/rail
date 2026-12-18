defmodule RailWeb.Utils.CalculateDocumentChangesTest do
  use ExUnit.Case, async: true

  import RailWeb.Utils.BuildDocumentBlocks
  import RailWeb.Utils.CalculateDocumentChanges

  test "a revision is the unchanged runs and each line it removed and added, in reading order, with their counts" do
    before = build_document_blocks("## Approach\n\nOne module decides.\n\n- Keep it.\n- Send once.")
    now = build_document_blocks("## Approach\n\nThe tray decides.\n\nIt claims first.\n\n- Keep it.")

    assert %{
             rows: [
               {:same, [%{kind: :heading, text: "Approach"}]},
               {:removed, %{kind: :paragraph, text: "One module decides."}},
               {:added, %{kind: :paragraph, text: "The tray decides."}},
               {:added, %{kind: :paragraph, text: "It claims first."}},
               {:same, [%{kind: :list_item, text: "Keep it."}]},
               {:removed, %{kind: :list_item, text: "Send once."}}
             ],
             removed: 2,
             added: 2
           } = calculate_document_changes(before, now)
  end

  test "a line that keeps its text but changes kind is removed and added" do
    assert %{rows: [{:removed, %{kind: :paragraph}}, {:added, %{kind: :heading}}], removed: 1, added: 1} =
             calculate_document_changes(build_document_blocks("Decides."), build_document_blocks("## Decides."))
  end

  test "the unchanged lines keep the earlier version's keys, which its comments are placed by" do
    [%{key: key}] = before = build_document_blocks("Decides.")

    assert %{rows: [{:same, [%{key: ^key}]}], removed: 0, added: 0} =
             calculate_document_changes(before, build_document_blocks("Decides."))

    assert %{rows: [], removed: 0, added: 0} = calculate_document_changes([], [])
  end
end
