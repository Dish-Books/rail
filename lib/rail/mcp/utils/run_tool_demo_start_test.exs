defmodule Rail.Mcp.Utils.RunToolDemoStartTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolDemoStart

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools
  alias Rail.Tools.BrowserRecorder
  alias Rail.Tools.Schemas.OsProcess

  setup do
    unique = System.unique_integer([:positive])
    scratch = Path.join([System.tmp_dir!(), "rail_start_test", to_string(unique)])
    task = %Task{id: "tsk_start_#{unique}", scratch_path: scratch, issue: %Issue{}}

    on_exit(fn ->
      Tools.stop_browser_recording(task)
      File.rm_rf(scratch)
    end)

    %{task: task, frames: Path.join([scratch, "demo", "frames.jsonl"])}
  end

  # A page nobody is touching paints nothing, so without the frame already on
  # screen the clock would wait for the first change and every caption before it
  # would pile up at 0:00.
  test "a take opens on what the browser is already showing", %{task: task, frames: frames} do
    expect(Tools, :start_browser_session, fn ^task, "demo", [existing: true, stage: :demo] -> {:ok, self()} end)
    stub(Tools, :get_browser_frame, fn ^task, "demo" -> Base.encode64("still page") end)

    assert {:ok, rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)
    assert rolling =~ "Recording."

    eventually(fn ->
      assert File.read!(Path.join([task.scratch_path, "demo", "frames", "000000.jpg"])) == "still page"

      assert [%{"file" => "000000.jpg", "at_ms" => 0}] =
               frames |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    end)

    assert BrowserRecorder.elapsed_ms(Tools.get_browser_recording(task)) >= 0
  end

  # A lead that drives a second browser films that one when it names it.
  test "a take films the browser it names", %{task: task} do
    expect(Tools, :start_browser_session, fn ^task, "signup", [existing: true, stage: :demo] -> {:ok, self()} end)
    stub(Tools, :get_browser_frame, fn ^task, "signup" -> Base.encode64("sign-up page") end)

    assert {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "signup"}, stage: :demo)

    eventually(fn ->
      assert File.read!(Path.join([task.scratch_path, "demo", "frames", "000000.jpg"])) == "sign-up page"
    end)
  end

  # Each agent that drives the app has a browser of its own, named for its part.
  test "a take that names no browser films the recorder's own", %{task: task} do
    expect(Tools, :start_browser_session, fn ^task, "demo", [existing: false, stage: :demo] -> {:ok, self()} end)
    stub(Tools, :get_browser_frame, fn ^task, "demo" -> Base.encode64("still page") end)

    assert {:ok, "Recording." <> _rest} = run_tool_demo_start(task, %{}, stage: :demo)
  end

  test "another stage's run that names no browser films the one named for its stage", %{task: task} do
    expect(Tools, :start_browser_session, fn ^task, "demo", [existing: false, stage: :demo] -> {:ok, self()} end)

    assert {:ok, "Recording." <> _rest} = run_tool_demo_start(task, %{}, stage: :demo)
  end

  test "a task whose workflow turned the demo off is refused, and nothing is filmed", %{task: task} do
    reject(Tools, :start_browser_session, 3)

    assert {:refused, "Not recording: the demo is off for this task's workflow" <> _rest} =
             run_tool_demo_start(%{task | issue: %Issue{skipped_steps: [:demo]}}, %{}, stage: :demo)

    refute Tools.get_browser_recording(task)
  end

  test "a browser name Rail will not key a browser by is refused", %{task: task} do
    assert {:refused, "`browser` is a name" <> _rest} =
             run_tool_demo_start(task, %{"browser" => "a/b"}, stage: :demo)

    assert {:refused, _not_text} = run_tool_demo_start(task, %{"browser" => 7}, stage: :demo)
    refute Tools.get_browser_recording(task)
  end

  test "a take of a browser that has painted nothing yet waits for its first paint", %{task: task, frames: frames} do
    expect(Tools, :start_browser_session, fn ^task, "demo", _opts -> {:ok, self()} end)

    assert {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    assert BrowserRecorder.elapsed_ms(Tools.get_browser_recording(task)) == 0
    refute File.exists?(frames)
  end

  # On a device the take is the device's own recording, its clock and captions beside it in the platform's folder.
  test "a take on iOS records the simulator and starts its clock and captions again", %{task: task} do
    ios = %OsProcess{platform: :ios}
    folder = Path.join([task.scratch_path, "demo", "ios"])
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "captions.jsonl"), "{}\n")
    take = Path.join(folder, "take.mp4")
    expect(Tools, :run_device, 2, fn ^ios, "record-start", [file: ^take] -> {:ok, ""} end)
    reject(Tools, :start_browser_session, 3)

    assert {:ok, "Recording the device's screen." <> _rest} =
             run_tool_demo_start(task, %{}, stage: :demo, os_process: ios)

    refute File.exists?(Path.join(folder, "captions.jsonl"))
    assert %{"started_ms" => started} = folder |> Path.join("take.json") |> File.read!() |> Jason.decode!()
    assert is_integer(started)

    # A second take while the first records starts over.
    assert {:ok, _again} = run_tool_demo_start(task, %{}, stage: :demo, os_process: ios)
  end

  test "a device that cannot record is said, and no clock starts", %{task: task} do
    android = %OsProcess{platform: :android}
    expect(Tools, :run_device, fn ^android, "record-start", _opts -> {:error, {:failed, "no device"}} end)
    assert {:refused, said} = run_tool_demo_start(task, %{}, stage: :demo, os_process: android)
    assert said =~ "Call device_connect first"
    refute File.exists?(Path.join([task.scratch_path, "demo", "android", "take.json"]))

    expect(Tools, :run_device, fn ^android, "record-start", _opts -> {:error, :not_running} end)
    assert {:error, :not_running} = run_tool_demo_start(task, %{}, stage: :demo, os_process: android)
  end
end
