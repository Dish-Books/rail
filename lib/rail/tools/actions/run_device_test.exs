defmodule Rail.Tools.Actions.RunDeviceTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup do
    # What runs on the Mac is quoted once for the pod's shell and once more for the Mac's.
    quote = fn value -> "'" <> String.replace(value, "'", ~S('\'')) <> "'" end
    %{os_process: %OsProcess{platform: :ios, task: %Task{scratch_path: "/srv/rail/scratch/tsk_1"}}, quote: quote}
  end

  test "runs the platform's device script on the Mac, over SSH from the agent's pod, with what it is to open", %{
    os_process: os_process,
    quote: quote
  } do
    remote =
      "RAIL_DEVICE_APP=#{quote.("/w/build/App.app")} " <>
        "RAIL_DEVICE_LINK=#{quote.("http://localhost:4000/sign-in?it's=1")} " <>
        "RAIL_DEVICE_PORT=#{quote.("4000")} " <>
        "RAIL_DEVICE_STATE=#{quote.("/srv/rail/scratch/tsk_1/.rail/device")} bash -s -- connect #{quote.("")}"

    expect(Tools, :run_in_sandbox, fn ^os_process, command, [timeout_ms: 360_000] ->
      # The device reaches the app's server in the pod on its own localhost.
      assert String.starts_with?(
               command,
               "ssh -F /tmp/rail-mac/config mac -f -N -o ExitOnForwardFailure=yes -R 4000:127.0.0.1:4000 2>/dev/null || true\n"
             )

      assert command =~ "\nssh -F /tmp/rail-mac/config mac #{quote.(remote)} <<'RAIL_DEVICE'\n"
      assert command =~ "xcrun simctl"
      refute command =~ "scp"
      {:ok, %{exit_code: 0, output: "device: ABC\n"}}
    end)

    assert {:ok, "device: ABC\n"} =
             Tools.run_device(os_process, "connect",
               app: "/w/build/App.app",
               link: "http://localhost:4000/sign-in?it's=1",
               port: 4000
             )
  end

  test "Android's has its own script, leaves out what it is not given, and brings its picture back to the pod", %{
    os_process: os_process
  } do
    expect(Tools, :run_in_sandbox, fn %OsProcess{platform: :android}, command, [timeout_ms: 30_000] ->
      assert command =~ ~S(bash -s -- shot '\''/s/qa/a.jpg'\''' <<'RAIL_DEVICE')
      assert command =~ "adb exec-out screencap"
      refute command =~ "RAIL_DEVICE_APP="
      refute command =~ "ExitOnForwardFailure"

      assert command =~
               "if [ $status -eq 0 ]; then mkdir -p '/s/qa' && " <>
                 "scp -q -F /tmp/rail-mac/config mac:'/s/qa/a.jpg' '/s/qa/a.jpg' || status=1; fi\n"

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
