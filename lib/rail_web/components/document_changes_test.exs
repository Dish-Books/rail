defmodule RailWeb.Components.DocumentChangesTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import RailWeb.Utils.BuildDocumentBlocks
  import RailWeb.Utils.CalculateDocumentChanges
  import RailWeb.Utils.CalculateDocumentComments

  alias Rail.Pipeline.Schemas.PlanComment
  alias RailWeb.Components.DocumentChanges

  setup_all do
    before =
      build_document_blocks(
        "## Approach\n\nKeep it.\n\nOne module decides.\n\nSend once.\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n```elixir\ndef go, do: :ok\n```"
      )

    now =
      build_document_blocks(
        "## Approach\n\nKeep it.\n\nOne module decides.\n\nThe tray decides.\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n```elixir\ndef go, do: :done\n```"
      )

    comment = %PlanComment{
      id: "pcm_sent",
      target: :plan,
      status: :sent,
      element_kind: :paragraph,
      element_text: "One module decides.",
      element_label: "Paragraph 2",
      element_occurrence: 1,
      body: "Which module?",
      inserted_at: ~U[2026-12-15 16:07:00Z],
      user: %{name: "Ada", login: "ada"}
    }

    %{
      changes: calculate_document_changes(before, now),
      placed: calculate_document_comments(before, [{comment, 1}]).placed
    }
  end

  test "removed and added lines are banded and named, and unchanged runs fold, but never the commented line", %{
    changes: changes,
    placed: placed
  } do
    html =
      (&DocumentChanges.document_changes/1)
      |> render_component(changes: changes, doc: :plan, placed: placed, target: nil)
      |> Floki.parse_fragment!()

    assert [removed_paragraph, removed_code] = Floki.find(html, "[data-change='removed']")
    assert Floki.text(removed_paragraph) =~ "Removed"
    assert Floki.text(removed_paragraph) =~ "Send once."
    assert Floki.text(removed_code) =~ ":ok"
    assert [added_paragraph, _added_code] = Floki.find(html, "[data-change='added']")
    assert Floki.text(added_paragraph) =~ "Added"
    assert Floki.text(added_paragraph) =~ "The tray decides."

    assert [first, second] = Floki.find(html, "details[data-qa='what_changed_same']")
    assert Floki.text(Floki.find(first, "summary")) =~ "2 unchanged lines"
    assert Floki.text(first) =~ "Keep it."
    assert Floki.text(Floki.find(second, "summary")) =~ "2 unchanged lines"

    assert [kept] = Floki.find(html, "[data-change='kept']")
    assert Floki.text(kept) =~ "One module decides."
    assert [_card] = Floki.find(kept, "#document-comment-pcm_sent[data-sent='true']")
    assert [class] = Floki.attribute(kept, "[id^='line-plan-']", "class")
    assert class =~ "bg-indigo-500/10"
    assert Floki.find(html, "[data-qa='line_comment_add']") == []
  end

  test "a line with no html, as a ticket's title is, reads as its text, and one unchanged line is counted alone" do
    title = %{key: "title-1", kind: :title, text: "Recordings", occurrence: 1, label: "Title", depth: 0, html: nil}
    renamed = %{title | key: "title-2", text: "Recordings play"}

    changes =
      calculate_document_changes([title, %{title | key: "estimate-1", kind: :estimate, text: "3 Points"}], [
        renamed,
        %{title | key: "estimate-1", kind: :estimate, text: "3 Points"}
      ])

    html =
      (&DocumentChanges.document_changes/1)
      |> render_component(changes: changes, doc: :ticket, placed: %{}, target: nil)
      |> Floki.parse_fragment!()

    assert Floki.text(Floki.find(html, "[data-change='removed']")) =~ "Recordings"
    assert Floki.text(Floki.find(html, "[data-change='added']")) =~ "Recordings play"
    assert Floki.text(Floki.find(html, "summary")) =~ "1 unchanged line"
    refute Floki.text(Floki.find(html, "summary")) =~ "lines"
  end
end
