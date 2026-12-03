defmodule Rail.Mcp.Utils.RunToolDemoCutTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolDemoCut
  import Rail.Mcp.Utils.RunToolDemoStart

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    task = learnings_task(project, "CUT-1", :review)
    stub(Tools, :start_browser_session, fn %{id: id}, "demo", _opts when id == task.id -> {:ok, self()} end)

    on_exit(fn ->
      Tools.stop_browser_recording(task)
      File.rm_rf(task.scratch_path)
    end)

    %{task: task}
  end

  test "a cut before the camera is on is refused and keeps nothing", %{task: task} do
    assert {:refused, said} = run_tool_demo_cut(task, %{}, [])
    assert said =~ "Call demo_start first"

    assert Pipeline.get_demo(task) == nil
  end

  test "a cut is kept at the recorder's clock", %{task: task} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    assert {:ok, "Cut at 0:00. What the page does from here to your next caption is left out of the video."} =
             run_tool_demo_cut(task, %{}, [])

    {:ok, _again} = run_tool_demo_cut(task, nil, [])

    assert %Demo{cuts: [0, 0]} = Pipeline.get_demo(task)
  end

  test "on a device a cut lands on the device take's clock, and none without a take", %{task: task} do
    ios = %OsProcess{platform: :ios}
    assert {:refused, _said} = run_tool_demo_cut(task, %{}, os_process: ios)

    {:ok, _demo} = Pipeline.start_demo_take(task, :ios, DateTime.utc_now())

    assert {:ok, "Cut at 0:0" <> _rest} = run_tool_demo_cut(task, %{}, os_process: ios)
    assert %Demo{cuts: [_at]} = Pipeline.get_demo(task, :ios)
    assert Pipeline.get_demo(task) == nil
  end
end
