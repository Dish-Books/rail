defmodule Rail.Triage.Utils.ExtractVideoFramesTest do
  use Rail.DataCase, async: true

  import Rail.Triage.Utils.ExtractVideoFrames

  alias Rail.Tools

  setup do
    dir = Path.join(System.tmp_dir!(), "triage_video_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "frames"))
    File.write!(Path.join([dir, "frames", "stale.jpg"]), "from the last pass")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, frames: Path.join(dir, "frames"), video: Path.join(dir, "approve.mov")}
  end

  test "a short video gives two frames a second, each timed", %{frames: frames, video: video} do
    stub(Tools, :run, fn
      "ffprobe", args, _opts ->
        assert List.last(args) == video
        {"1.5\n", 0}

      "ffmpeg", args, _opts ->
        assert ["-v", "error", "-y", "-i", ^video, "-vf", "fps=2.0000,scale='min(1280,iw)':-2" | _rest] = args
        assert List.last(args) == Path.join(frames, "%04d.jpg")
        for n <- 1..3, do: File.write!(Path.join(frames, "000#{n}.jpg"), "frame #{n}")
        {"", 0}
    end)

    assert {:ok, [{first, 0}, {second, 500}, {third, 1000}]} = extract_video_frames(video, frames)
    assert [first, second, third] == Enum.map(1..3, &Path.join(frames, "000#{&1}.jpg"))
    refute File.exists?(Path.join(frames, "stale.jpg"))
  end

  test "a long video is spread over sixty frames", %{frames: frames, video: video} do
    stub(Tools, :run, fn
      "ffprobe", _args, _opts ->
        {"240.0\n", 0}

      "ffmpeg", args, _opts ->
        assert "fps=0.2500,scale='min(1280,iw)':-2" in args
        assert ["-frames:v", "60"] == args |> Enum.drop_while(&(&1 != "-frames:v")) |> Enum.take(2)
        for n <- 1..2, do: File.write!(Path.join(frames, "000#{n}.jpg"), "frame #{n}")
        {"", 0}
    end)

    assert {:ok, [{_first, 0}, {_second, 4000}]} = extract_video_frames(video, frames)
  end

  test "a video ffmpeg cannot read, one with no frames, and a machine without ffmpeg each say so", %{
    frames: frames,
    video: video
  } do
    stub(Tools, :run, fn "ffprobe", _args, _opts -> {"approve.mov: Invalid data found\n", 1} end)
    assert {:error, :unreadable} = extract_video_frames(video, frames)

    stub(Tools, :run, fn "ffprobe", _args, _opts -> {"N/A\n", 0} end)
    assert {:error, :unreadable} = extract_video_frames(video, frames)

    stub(Tools, :run, fn
      "ffprobe", _args, _opts -> {"3.0\n", 0}
      "ffmpeg", _args, _opts -> {"moov atom not found\n", 1}
    end)

    assert {:error, {:ffmpeg, "moov atom not found"}} = extract_video_frames(video, frames)

    stub(Tools, :run, fn
      "ffprobe", _args, _opts -> {"3.0\n", 0}
      "ffmpeg", _args, _opts -> {"", 0}
    end)

    assert {:error, :no_frames} = extract_video_frames(video, frames)

    stub(Tools, :run, fn
      "ffprobe", _args, _opts -> {"3.0\n", 0}
      "ffmpeg", _args, _opts -> {:error, :timeout}
    end)

    assert {:error, :timeout} = extract_video_frames(video, frames)

    stub(Tools, :run, fn "ffprobe", _args, _opts -> {:error, %ErlangError{original: :enoent}} end)
    assert {:error, %ErlangError{original: :enoent}} = extract_video_frames(video, frames)
  end
end
