defmodule RailWeb.Components.WorkingRunTest do
  use Rail.DataCase, async: true

  import Phoenix.LiveViewTest

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Roles.Schemas.Role
  alias RailWeb.Components.WorkingRun

  test "names the run's role and its state, in the state's color and icon" do
    demo = %Role{name: "Demo Presenter", stage: :demo}

    for {status, said, icon, color} <- [
          {:running, "Demo Presenter running", "pi-play-circle", "text-blue-600"},
          {:waiting_for_resources, "Demo Presenter waiting for resources", "pi-hourglass-medium", "text-violet-600"},
          {:waiting_for_usage, "Demo Presenter waiting for usage", "pi-gauge", "text-violet-600"}
        ] do
      line =
        (&WorkingRun.working_run/1)
        |> render_component(id: "working", run: %Run{status: status, role: demo})
        |> Floki.parse_fragment!()
        |> Floki.find("#working[data-qa=working-run]")

      assert line |> Floki.text() |> String.split() |> Enum.join(" ") == said
      assert [_icon] = Floki.find(line, "span.#{icon}[aria-hidden=true]")
      assert [classes] = Floki.attribute(line, "class")
      assert classes =~ color
      assert classes =~ "text-sm"
    end
  end
end
