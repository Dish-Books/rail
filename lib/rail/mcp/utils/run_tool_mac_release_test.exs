defmodule Rail.Mcp.Utils.RunToolMacReleaseTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolMacRelease

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  test "gives back the Mac the calling turn holds" do
    engineer = %OsProcess{id: "proc_engineer", task_id: "tsk_mac"}
    expect(Tools, :release_mac, fn ^engineer -> :ok end)

    assert {:ok, "The Mac is released."} = run_tool_mac_release(%Task{id: "tsk_mac"}, %{}, os_process: engineer)
  end
end
