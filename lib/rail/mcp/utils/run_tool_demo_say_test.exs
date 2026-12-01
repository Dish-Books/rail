defmodule Rail.Mcp.Utils.RunToolDemoSayTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolDemoSay
  import Rail.Mcp.Utils.RunToolDemoStart

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup do
    unique = System.unique_integer([:positive])
    scratch = Path.join([System.tmp_dir!(), "rail_say_test", to_string(unique)])
    task = %Task{id: "tsk_say_#{unique}", scratch_path: scratch, issue: %Issue{}}

    # A take films a browser browser_connect opened; which page it shows is no caption's business.
    stub(Tools, :start_browser_session, fn ^task, "demo", _opts -> {:ok, self()} end)

    on_exit(fn ->
      Tools.stop_browser_recording(task)
      File.rm_rf(scratch)
    end)

    written = fn ->
      [scratch, "demo", "captions.jsonl"]
      |> Path.join()
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
    end

    %{task: task, written: written}
  end

  # A caption belongs to a video, so there has to be one being recorded.
  test "a caption before the camera is on belongs to no video", %{task: task} do
    assert {:refused, said} = run_tool_demo_say(task, %{"text" => "Entering a bill"}, [])
    assert said =~ "Call demo_start first"

    refute File.exists?(Path.join([task.scratch_path, "demo", "captions.jsonl"]))
  end

  test "stamps the caption against the recording's clock", %{task: task, written: written} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    assert {:ok, said} = run_tool_demo_say(task, %{"text" => "Entering a bill for Sysco"}, [])
    assert said =~ "Said at 0:00"
    assert said =~ "while the caption is up"

    assert [%{"at_ms" => 0, "text" => "Entering a bill for Sysco", "criterion" => nil}] = written.()
  end

  # The criterion is what says the walkthrough covered the ticket rather than
  # wandering around the application, so it is carried through untouched.
  test "a beat that proves a criterion says which", %{task: task, written: written} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    {:ok, _said} =
      run_tool_demo_say(
        task,
        %{"text" => "The bill appears on the list", "criterion" => "A saved bill is listed immediately"},
        []
      )

    assert [%{"criterion" => "A saved bill is listed immediately"}] = written.()
  end

  test "every beat is kept, in the order it was said", %{task: task, written: written} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    {:ok, _first} = run_tool_demo_say(task, %{"text" => "Opening the bills page"}, [])
    {:ok, _second} = run_tool_demo_say(task, %{"text" => "Entering a bill"}, [])

    assert [%{"text" => "Opening the bills page"}, %{"text" => "Entering a bill"}] = written.()
  end

  test "every page open on the task hears a caption land", %{task: %{id: task_id} = task} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    {:ok, _said} = run_tool_demo_say(task, %{"text" => "Opening the bills page"}, [])

    assert_received {:output_saved, ^task_id}
  end

  # The caption is spoken word for word, and a symbol has no one way to be said.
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

    refute File.exists?(Path.join([task.scratch_path, "demo", "captions.jsonl"]))
  end

  test "a caption of words, numbers and sentence punctuation is recorded", %{task: task, written: written} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    assert {:ok, _said} =
             run_tool_demo_say(task, %{"text" => "Sysco's 3 bills, 40 dollars each: all paid. Done? Yes!"}, [])

    assert [%{"text" => "Sysco's 3 bills, 40 dollars each: all paid. Done? Yes!"}] = written.()
  end

  test "a call with no words to say records nothing", %{task: task} do
    {:ok, _rolling} = run_tool_demo_start(task, %{"browser" => "demo"}, stage: :demo)

    assert {:refused, "demo_say needs a `text`. Nothing was recorded."} = run_tool_demo_say(task, %{}, [])

    refute File.exists?(Path.join([task.scratch_path, "demo", "captions.jsonl"]))
  end

  test "on a device a caption lands on the device take's clock, in its platform's folder", %{task: task} do
    ios = %OsProcess{platform: :ios}
    folder = Path.join([task.scratch_path, "demo", "ios"])
    assert {:refused, said} = run_tool_demo_say(task, %{"text" => "Here is the bill"}, os_process: ios)
    assert said =~ "Call demo_start first"

    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "take.json"), Jason.encode!(%{started_ms: System.system_time(:millisecond) - 2_000}))

    assert {:ok, "Said at 0:0" <> _rest} = run_tool_demo_say(task, %{"text" => "Here is the bill"}, os_process: ios)

    assert [%{"text" => "Here is the bill", "at_ms" => at_ms}] =
             folder
             |> Path.join("captions.jsonl")
             |> File.read!()
             |> String.split("\n", trim: true)
             |> Enum.map(&Jason.decode!/1)

    assert at_ms >= 2_000
    refute File.exists?(Path.join([task.scratch_path, "demo", "captions.jsonl"]))
  end

  test "a device take whose clock is unreadable is no take", %{task: task} do
    folder = Path.join([task.scratch_path, "demo", "android"])
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "take.json"), "{}")

    assert {:refused, _said} = run_tool_demo_say(task, %{"text" => "Here"}, os_process: %OsProcess{platform: :android})
  end
end
