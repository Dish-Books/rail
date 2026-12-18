defmodule RailWeb.Components.AsOfBarTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Rail.Pipeline.Schemas.PlanComment
  alias RailWeb.Components.AsOfBar

  setup_all do
    comment = %PlanComment{
      id: "pcm_1",
      user_id: "usr_ada",
      inserted_at: ~U[2026-12-15 16:07:00Z],
      user: %{name: nil, login: "ada"}
    }

    %{comment: comment, revision: %{agent: "Plan", at: ~U[2026-12-15 16:12:00Z], removed: 1, added: 2}}
  end

  test "names the text, when the comment was left and by whom, and switches to What changed after once revised", %{
    comment: comment,
    revision: revision
  } do
    html =
      (&AsOfBar.as_of_bar/1)
      |> render_component(
        what: "The plan",
        comment: comment,
        reader_id: "usr_grace",
        view: "after",
        revision: revision,
        target: nil
      )
      |> Floki.parse_fragment!()

    assert Floki.text(Floki.find(html, "#as-of-what")) =~
             ~r/The plan as it read at\s+Dec 15, 4:07 PM UTC\s*, when ada commented\. Read-only\./

    assert Floki.attribute(html, "#as-of-view-after", "disabled") == []
    assert Floki.attribute(html, "#as-of-view-after", "aria-pressed") == ["true"]
    assert Floki.text(Floki.find(html, "#as-of-view-after")) =~ "What changed after"
    assert Floki.attribute(html, "#as-of-latest", "phx-click") == ["as_of_latest"]

    assert Floki.text(Floki.find(html, "#as-of-revision")) =~
             ~r/Revised by Plan at\s+Dec 15, 4:12 PM UTC\s+· 1 line removed, 2 added/

    assert Floki.find(html, "#as-of-waiting") == []
  end

  test "reads you for the reader's own comment, and Not revised since, held off, before any revision", %{
    comment: comment,
    revision: revision
  } do
    html =
      (&AsOfBar.as_of_bar/1)
      |> render_component(
        what: "The ticket",
        comment: comment,
        reader_id: "usr_ada",
        view: "read",
        working: "Plan",
        target: nil
      )
      |> Floki.parse_fragment!()

    assert Floki.text(Floki.find(html, "#as-of-what")) =~ "when you commented"
    assert Floki.attribute(html, "#as-of-view-after", "disabled") == ["disabled"]
    assert Floki.text(Floki.find(html, "#as-of-view-after")) =~ "Not revised since"
    assert Floki.text(Floki.find(html, "#as-of-waiting")) =~ "Plan is working on the comments. Its next save shows here."

    read =
      (&AsOfBar.as_of_bar/1)
      |> render_component(
        what: "The ticket",
        comment: comment,
        reader_id: "usr_ada",
        view: "read",
        revision: %{revision | removed: 3},
        target: nil
      )
      |> Floki.parse_fragment!()

    assert Floki.find(read, "#as-of-revision") == []
    assert Floki.find(read, "#as-of-waiting") == []

    after_view =
      (&AsOfBar.as_of_bar/1)
      |> render_component(
        what: "The ticket",
        comment: comment,
        reader_id: "usr_ada",
        view: "after",
        revision: %{revision | removed: 3},
        target: nil
      )
      |> Floki.parse_fragment!()

    assert Floki.text(Floki.find(after_view, "#as-of-revision")) =~ "3 lines removed, 2 added"
  end
end
