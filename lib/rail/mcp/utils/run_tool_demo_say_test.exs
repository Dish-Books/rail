defmodule Rail.Mcp.Utils.RunToolDemoSayTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolDemoSay
  import Rail.Mcp.Utils.RunToolDemoStart

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DemoBeat
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    task = learnings_task(project, "SAY-1", :review)
    stub(Tools, :start_browser_session, fn %{id: id}, "demo", _opts when id == task.id -> {:ok, self()} end)

    on_exit(fn ->
      Tools.stop_browser_recording(task)
      File.rm_rf(task.scratch_path)
    end)

    %{task: task}
  end

  test "a caption before the camera is on belongs to no video", %{task: task} do
    assert {:refused, said} = run_tool_demo_say(task, %{"text" => "Entering a bill"}, [])
    assert said =~ "Call demo_start first"

    assert [] = Pipeline.list_demo_beats(task)
  end

  test "stamps the caption against the recording's clock", %{task: task} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    assert {:ok, said} = run_tool_demo_say(task, %{"text" => "Entering a bill for Sysco"}, [])
    assert said =~ "Said at 0:00"
    assert said =~ "while the caption is up"

    assert [%DemoBeat{recorded_ms: 0, text: "Entering a bill for Sysco", criterion: nil}] =
             Pipeline.list_demo_beats(task)
  end

  test "a beat that proves a criterion says which, and a criterion that is not text is none", %{task: task} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    {:ok, _said} =
      run_tool_demo_say(
        task,
        %{"text" => "The bill appears on the list", "criterion" => "A saved bill is listed immediately"},
        []
      )

    {:ok, _said} = run_tool_demo_say(task, %{"text" => "Then it is paid", "criterion" => 3}, [])

    assert [%DemoBeat{criterion: "A saved bill is listed immediately"}, %DemoBeat{criterion: nil}] =
             Pipeline.list_demo_beats(task)
  end

  test "every beat is kept, in the order it was said", %{task: task} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    {:ok, _first} = run_tool_demo_say(task, %{"text" => "Opening the bills page"}, [])
    {:ok, _second} = run_tool_demo_say(task, %{"text" => "Entering a bill"}, [])

    assert [%DemoBeat{text: "Opening the bills page"}, %DemoBeat{text: "Entering a bill"}] =
             Pipeline.list_demo_beats(task)
  end

  test "every page open on the task hears a caption land", %{task: %{id: task_id} = task} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    {:ok, _said} = run_tool_demo_say(task, %{"text" => "Opening the bills page"}, [])

    assert_received {:output_saved, ^task_id}
  end

  test "a caption holding a symbol is refused naming it, and nothing is recorded", %{task: task} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    for {text, named} <- [
          {"Picking Cash - Main as the account", ~s|"-"|},
          {"Bank/Cash is listed", ~s|"/"|},
          {"Bills & payments", ~s|"&"|},
          {"Opening the list (all of it)", ~s|"(", ")"|},
          {"A bill for $40 - paid", ~s|"$", "-"|}
        ] do
      assert {:refused, said} = run_tool_demo_say(task, %{"text" => text}, [])
      assert said =~ "#{named} cannot be said"
      assert said =~ "Nothing was recorded."
    end

    assert [] = Pipeline.list_demo_beats(task)
  end

  test "a caption of words, numbers and sentence punctuation is recorded", %{task: task} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    assert {:ok, _said} =
             run_tool_demo_say(task, %{"text" => "Sysco's 3 bills, 40 dollars each: all paid. Done? Yes!"}, [])

    assert [%DemoBeat{text: "Sysco's 3 bills, 40 dollars each: all paid. Done? Yes!"}] = Pipeline.list_demo_beats(task)
  end

  test "a call with no words to say records nothing", %{task: task} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    assert {:refused, "demo_say needs a `text`. Nothing was recorded."} = run_tool_demo_say(task, %{}, [])

    assert {:refused, "demo_say needs a `text` that says something. Nothing was recorded."} =
             run_tool_demo_say(task, %{"text" => "   "}, [])

    assert [] = Pipeline.list_demo_beats(task)
  end

  test "on a device a caption lands on the device take's clock, on its platform's beats", %{task: task} do
    ios = %OsProcess{platform: :ios}
    assert {:refused, said} = run_tool_demo_say(task, %{"text" => "Here is the bill"}, os_process: ios)
    assert said =~ "Call demo_start first"

    {:ok, _demo} = Pipeline.start_demo_take(task, :ios, DateTime.add(DateTime.utc_now(), -2_000, :millisecond))

    assert {:ok, "Said at 0:0" <> _rest} = run_tool_demo_say(task, %{"text" => "Here is the bill"}, os_process: ios)

    assert [%DemoBeat{text: "Here is the bill", recorded_ms: at_ms}] = Pipeline.list_demo_beats(task, :ios)
    assert at_ms >= 2_000
    assert [] = Pipeline.list_demo_beats(task)
  end

  test "a device demo with no take running is no take", %{task: task} do
    {:ok, _demo} = Pipeline.save_demo_cut(task, :android, 0)

    assert {:refused, _said} = run_tool_demo_say(task, %{"text" => "Here"}, os_process: %OsProcess{platform: :android})
  end
end
