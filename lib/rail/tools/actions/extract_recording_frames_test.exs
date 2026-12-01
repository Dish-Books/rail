defmodule Rail.Tools.Actions.ExtractRecordingFramesTest do
  use Rail.DataCase, async: true

  alias Rail.Tools

  # ffmpeg is the edge, reached through `Tools.run/3`, as the encode's tests have it.
  setup do
    directory = Path.join(System.tmp_dir!(), "device_take_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(directory, "frames"))
    File.write!(Path.join([directory, "frames", "stale.jpg"]), "from the last take")
    on_exit(fn -> File.rm_rf(directory) end)
    %{directory: directory, video: Path.join(directory, "take.mp4")}
  end

  test "writes a device recording's frames ten a second, timed as a browser take's are", %{
    directory: directory,
    video: video
  } do
    expect(Tools, :run, fn "ffmpeg", ["-y", "-i", ^video, "-vf", "fps=10", "-q:v", "4", pattern], _opts ->
      assert pattern == Path.join([directory, "frames", "%06d.jpg"])
      for n <- 1..3, do: File.write!(Path.join([directory, "frames", "00000#{n}.jpg"]), "frame #{n}")
      {"", 0}
    end)

    assert :ok = Tools.extract_recording_frames(video, directory)
    refute File.exists?(Path.join([directory, "frames", "stale.jpg"]))

    assert File.read!(Path.join(directory, "frames.jsonl")) ==
             ~s({"file":"000001.jpg","at_ms":0}\n{"file":"000002.jpg","at_ms":100}\n{"file":"000003.jpg","at_ms":200}\n)
  end

  test "a recording with no frames, one ffmpeg refuses, and a machine with no ffmpeg each say so", %{
    directory: directory,
    video: video
  } do
    expect(Tools, :run, fn "ffmpeg", _argv, _opts -> {"", 0} end)
    assert {:error, :nothing_recorded} = Tools.extract_recording_frames(video, directory)

    expect(Tools, :run, fn "ffmpeg", _argv, _opts -> {"moov atom not found\n", 1} end)
    assert {:error, {:encode_failed, "moov atom not found"}} = Tools.extract_recording_frames(video, directory)

    expect(Tools, :run, fn "ffmpeg", _argv, _opts -> raise ErlangError, original: :enoent end)
    assert {:error, :no_ffmpeg} = Tools.extract_recording_frames(video, directory)
  end
end
