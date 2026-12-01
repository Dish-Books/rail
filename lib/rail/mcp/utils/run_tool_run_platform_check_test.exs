defmodule Rail.Mcp.Utils.RunToolRunPlatformCheckTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolRunPlatformCheck

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools.Schemas.OsProcess

  setup do
    %{task: %Task{id: "tsk_check"}, engineer: %OsProcess{id: "proc_engineer", platform: :web}}
  end

  test "runs the command in the platform's sandbox and answers with its exit status and output", %{
    task: task,
    engineer: engineer
  } do
    expect(Pipeline, :run_platform_check, fn ^task, ^engineer, :ios, "xcodebuild test" ->
      {:ok, %{output: "\e[32mTest Succeeded\e[0m\n", exit_code: 0}}
    end)

    assert {:ok, "Exit status: 0\n\nTest Succeeded\n"} =
             run_tool_run_platform_check(task, %{"platform" => "ios", "command" => "xcodebuild test"},
               os_process: engineer
             )
  end

  test "a long output comes back as its end", %{task: task, engineer: engineer} do
    expect(Pipeline, :run_platform_check, fn ^task, ^engineer, :android, "gradle test" ->
      {:ok, %{output: String.duplicate("a", 25_000) <> "the end", exit_code: 1}}
    end)

    assert {:ok, "Exit status: 1\n\n(the start is cut)\n" <> tail} =
             run_tool_run_platform_check(task, %{"platform" => "android", "command" => "gradle test"},
               os_process: engineer
             )

    assert String.length(tail) == 20_000
    assert String.ends_with?(tail, "the end")
  end

  test "a check that never finished, or that Rail could not run, is said", %{task: task, engineer: engineer} do
    expect(Pipeline, :run_platform_check, fn _task, _engineer, :web, "mix test" -> {:error, :timeout} end)

    assert {:refused, said} =
             run_tool_run_platform_check(task, %{"platform" => "web", "command" => "mix test"}, os_process: engineer)

    assert said =~ "neither started nor finished in time"

    expect(Pipeline, :run_platform_check, fn _task, _engineer, :web, "mix test" -> {:error, :not_running} end)

    assert {:error, :not_running} =
             run_tool_run_platform_check(task, %{"platform" => "web", "command" => "mix test"}, os_process: engineer)
  end

  test "a platform Rail does not know, or no command, runs nothing", %{task: task, engineer: engineer} do
    reject(Pipeline, :run_platform_check, 4)

    for arguments <- [%{"platform" => "windows", "command" => "x"}, %{"platform" => "ios"}, %{}] do
      assert {:refused, said} = run_tool_run_platform_check(task, arguments, os_process: engineer)
      assert said =~ "Nothing ran"
    end
  end
end
