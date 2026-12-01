defmodule Rail.Tools.Actions.CaptureDeviceEvidenceTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup do
    scratch = Path.join(System.tmp_dir!(), "device_evidence_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(scratch) end)
    task = %Task{id: "tsk_device", scratch_path: scratch}
    %{os_process: %OsProcess{platform: :ios, task: task}, task: task, scratch: scratch}
  end

  test "photographs the device into its platform's QA folder and brings the picture to Rail", %{
    os_process: os_process,
    task: task,
    scratch: scratch
  } do
    expect(Tools, :run_device, fn ^os_process, "shot", [file: path] ->
      assert path =~ ~r{^#{scratch}/qa/ios/shots/bill-list-after-save-\d+\.jpg$}
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "jpeg")
      {:ok, ""}
    end)

    expect(Tools, :fetch_scratch_file, fn ^task, _path, [platform: :ios] -> :ok end)

    assert {:ok, "ios/shots/bill-list-after-save-" <> _rest, "jpeg"} =
             Tools.capture_device_evidence(os_process, "Bill list, after Save!")
  end

  test "a screen state's goes in that state's folder, and a name with nothing to keep is a shot", %{
    os_process: os_process
  } do
    stub(Tools, :run_device, fn _os_process, "shot", [file: path] ->
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "jpeg")
      {:ok, ""}
    end)

    stub(Tools, :fetch_scratch_file, fn _task, _path, _opts -> :ok end)

    assert {:ok, "android/screens/android-bill-list/" <> _time, "jpeg"} =
             Tools.capture_device_evidence(%{os_process | platform: :android}, "Bill list", key: "android-bill-list")

    assert {:ok, "ios/shots/shot-" <> _unique, "jpeg"} = Tools.capture_device_evidence(os_process, "!!!")
  end

  test "a device that could not be read, or a picture that never arrived, saves nothing", %{os_process: os_process} do
    expect(Tools, :run_device, fn _os_process, "shot", _opts -> {:error, {:failed, "no device"}} end)
    assert {:error, {:failed, "no device"}} = Tools.capture_device_evidence(os_process, "Bill list")

    expect(Tools, :run_device, fn _os_process, "shot", _opts -> {:ok, ""} end)
    expect(Tools, :fetch_scratch_file, fn _task, _path, _opts -> {:error, :missing} end)
    assert {:error, :missing} = Tools.capture_device_evidence(os_process, "Bill list")
  end
end
