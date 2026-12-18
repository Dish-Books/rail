defmodule RailWeb.Components.SegmentedControlTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias RailWeb.Components.SegmentedControl

  test "presses the selected option and leaves the rest unpressed" do
    html =
      (&SegmentedControl.segmented_control/1)
      |> render_component(
        id: "picker",
        options: [one: "One", two: "Two"],
        selected: :two,
        event: "pick",
        value_name: "choice"
      )
      |> Floki.parse_fragment!()

    assert Floki.attribute(html, "#picker-one", "aria-pressed") == ["false"]
    assert Floki.attribute(html, "#picker-two", "aria-pressed") == ["true"]
    assert Floki.attribute(html, "#picker-two", "phx-click") == ["pick"]
    assert Floki.attribute(html, "#picker-two", "phx-value-choice") == ["two"]
    assert Floki.attribute(html, "#picker-two", "phx-target") == []
    assert Floki.text(Floki.find(html, "#picker-two")) =~ "Two"
  end

  test "sends the event to a target and names options off their own prefix when given" do
    html =
      (&SegmentedControl.segmented_control/1)
      |> render_component(
        id: "picker",
        option_id: "choice",
        options: [one: "One"],
        selected: :one,
        event: "pick",
        target: "#pane",
        value_name: "choice"
      )
      |> Floki.parse_fragment!()

    assert Floki.attribute(html, "#choice-one", "phx-target") == ["#pane"]
    assert Floki.find(html, "#picker-one") == []
  end

  test "an option with an icon draws it and keeps its label as its name, one without draws as before" do
    html =
      (&SegmentedControl.segmented_control/1)
      |> render_component(
        id: "picker",
        options: [{:wrap, "Wrap", "pi-arrow-u-down-left"}, {:scroll, "Scroll"}],
        selected: :wrap,
        event: "pick",
        value_name: "choice"
      )
      |> Floki.parse_fragment!()

    assert [_icon] = Floki.find(html, "#picker-wrap .pi-arrow-u-down-left")

    assert Floki.attribute(html, "#picker-wrap", "title") == ["Wrap"]
    assert Floki.attribute(html, "#picker-wrap", "aria-label") == ["Wrap"]
    assert html |> Floki.find("#picker-wrap") |> Floki.text() |> String.trim() == "Wrap"

    assert Floki.attribute(html, "#picker-scroll", "title") == []
    assert Floki.attribute(html, "#picker-scroll", "aria-label") == []
    assert Floki.find(html, "#picker-scroll span") == []
    assert html |> Floki.find("#picker-scroll") |> Floki.text() |> String.trim() == "Scroll"
  end

  test "a disabled control is drawn with every option unpressable, and an enabled one with none" do
    render = fn disabled ->
      (&SegmentedControl.segmented_control/1)
      |> render_component(
        id: "picker",
        options: [one: "One", two: "Two"],
        selected: :one,
        event: "pick",
        value_name: "choice",
        disabled: disabled
      )
      |> Floki.parse_fragment!()
    end

    assert [_one, _two] = Floki.find(render.(true), "button[disabled]")
    assert Floki.find(render.(false), "button[disabled]") == []
  end

  test "holds off only the options named in disabled_values" do
    html =
      (&SegmentedControl.segmented_control/1)
      |> render_component(
        id: "picker",
        options: [{"read", "As it read"}, {"after", "Not revised since"}],
        disabled_values: ["after"],
        selected: "read",
        event: "pick",
        value_name: "view"
      )
      |> Floki.parse_fragment!()

    assert Floki.attribute(html, "#picker-read", "disabled") == []
    assert Floki.attribute(html, "#picker-after", "disabled") == ["disabled"]
  end
end
