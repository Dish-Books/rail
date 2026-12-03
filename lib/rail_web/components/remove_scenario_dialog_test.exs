defmodule RailWeb.Components.RemoveScenarioDialogTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Rail.Issues.Schemas.TestingImage
  alias Rail.Issues.Schemas.TestingScenario
  alias RailWeb.Components.RemoveScenarioDialog

  test "names the scenario and what goes with it, and confirms with the scenario's ids" do
    scenario = %{
      TestingScenario.agent("Open the export")
      | note: "Cut off",
        images: [%TestingImage{url: "https://x/a.png", name: "a.png"}]
    }

    html =
      (&RemoveScenarioDialog.remove_scenario_dialog/1)
      |> render_component(issue_id: "iss_1", scenario: scenario, number: 3)
      |> Floki.parse_fragment!()

    assert html |> Floki.find("#remove-scenario-title") |> Floki.text() |> String.trim() == "Remove scenario 3?"
    assert html |> Floki.find("#remove-scenario-text") |> Floki.text() |> String.trim() == "Open the export"

    assert html |> Floki.find("#remove-scenario-loses") |> Floki.text() |> String.trim() ==
             "Its note and 1 picture will be removed with it. They can't be brought back."

    assert Floki.attribute(html, "#confirm-remove-scenario", "phx-click") == ["confirm_remove_scenario"]
    assert Floki.attribute(html, "#confirm-remove-scenario", "phx-value-scenario_id") == [scenario.id]
    assert Floki.attribute(html, "#confirm-remove-scenario", "phx-value-issue_id") == ["iss_1"]
    assert Floki.attribute(html, "#cancel-remove-scenario", "phx-click") == ["close_remove_scenario"]
    assert Floki.attribute(html, "#remove-scenario-close", "phx-click") == ["close_remove_scenario"]
    assert Floki.attribute(html, "#remove-scenario-backdrop", "phx-key") == ["Escape"]
  end

  test "names only the pictures when the note is blank, and only the note when there are none" do
    images = [%TestingImage{url: "https://x/a.png", name: "a.png"}, %TestingImage{url: "https://x/b.png", name: "b.png"}]
    pictured = %{TestingScenario.agent("Open the export") | note: "  ", images: images}
    noted = %{TestingScenario.agent("Open the export") | note: "Cut off"}

    assert render_component(&RemoveScenarioDialog.remove_scenario_dialog/1,
             issue_id: "iss_1",
             scenario: pictured,
             number: 1
           ) =~ "Its 2 pictures will be removed with it."

    assert render_component(&RemoveScenarioDialog.remove_scenario_dialog/1,
             issue_id: "iss_1",
             scenario: noted,
             number: 1
           ) =~ "Its note will be removed with it."
  end
end
