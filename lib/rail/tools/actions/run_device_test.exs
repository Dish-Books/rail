defmodule Rail.Tools.Actions.RunDeviceTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup do
    %{os_process: %OsProcess{platform: :ios, task: %Task{scratch_path: "/srv/rail/scratch/tsk_1"}}}
  end

  test "runs the platform's device script in the agent's sandbox with what it is to open", %{os_process: os_process} do
    expect(Tools, :run_in_sandbox, fn ^os_process, command, [timeout_ms: 360_000] ->
      assert command =~ "RAIL_DEVICE_STATE='/srv/rail/scratch/tsk_1/.rail/device'"
      assert command =~ "RAIL_DEVICE_APP='/w/build/App.app'"
      assert command =~ ~S(RAIL_DEVICE_LINK='http://localhost:4000/sign-in?it'\''s=1')
      assert command =~ "RAIL_DEVICE_PORT='4000'"
      assert command =~ "bash -s -- connect '' <<'RAIL_DEVICE'\n"
      assert command =~ "xcrun simctl"
      {:ok, %{exit_code: 0, output: "device: ABC\n"}}
    end)

    assert {:ok, "device: ABC\n"} =
             Tools.run_device(os_process, "connect",
               app: "/w/build/App.app",
               link: "http://localhost:4000/sign-in?it's=1",
               port: 4000
             )
  end

  test "Android's has its own script, and leaves out what it is not given", %{os_process: os_process} do
    expect(Tools, :run_in_sandbox, fn %OsProcess{platform: :android}, command, [timeout_ms: 30_000] ->
      assert command =~ "bash -s -- shot '/s/qa/a.jpg'"
      assert command =~ "adb exec-out screencap"
      refute command =~ "RAIL_DEVICE_APP="
      {:ok, %{exit_code: 0, output: ""}}
    end)

    assert {:ok, ""} = Tools.run_device(%{os_process | platform: :android}, "shot", file: "/s/qa/a.jpg")
  end

  test "says what the script said when it could not, and what kept it from running", %{os_process: os_process} do
    expect(Tools, :run_in_sandbox, fn _os_process, _command, [timeout_ms: 120_000] ->
      {:ok, %{exit_code: 1, output: "Nothing is recording."}}
    end)

    assert {:error, {:failed, "Nothing is recording."}} = Tools.run_device(os_process, "record-stop")

    expect(Tools, :run_in_sandbox, fn _os_process, _command, _opts -> {:error, :not_running} end)
    assert {:error, :not_running} = Tools.run_device(os_process, "record-start", file: "/s/take.mp4")
  end
end
