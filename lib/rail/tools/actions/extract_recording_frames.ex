defmodule Rail.Tools.Actions.ExtractRecordingFrames do
  @moduledoc """
  Turns a device's screen recording into the frames and timings a browser take is written as, so a demo on iOS or
  Android goes through the same captions, voice-over and ffmpeg encode to WebM (`encode_recording/3`).
  """

  alias Rail.Tools

  @fps 10

  @doc """
  Writes `video`'s frames into `directory`'s `frames/` with `frames.jsonl` beside it. Returns `:ok`, `{:error,
  :nothing_recorded}` for a video with no frames, `{:error, :no_ffmpeg}`, or `{:error, {:encode_failed, output}}`.
  """
  def extract_recording_frames(video, directory) do
    frames = Path.join(directory, "frames")
    File.rm_rf!(frames)
    File.mkdir_p!(frames)

    args = ["-y", "-i", video, "-vf", "fps=#{@fps}", "-q:v", "4", Path.join(frames, "%06d.jpg")]

    case run(args) do
      {:ok, {_output, 0}} -> index(directory, frames |> File.ls!() |> Enum.sort())
      {:ok, {output, _failed}} -> {:error, {:encode_failed, String.trim(output)}}
      {:error, :no_ffmpeg} -> {:error, :no_ffmpeg}
    end
  end

  defp run(args) do
    {:ok, Tools.run("ffmpeg", args, stderr_to_stdout: true)}
  rescue
    ErlangError -> {:error, :no_ffmpeg}
  end

  defp index(_directory, []), do: {:error, :nothing_recorded}

  defp index(directory, files) do
    lines =
      files
      |> Enum.with_index()
      |> Enum.map(fn {file, index} -> [Jason.encode_to_iodata!(%{file: file, at_ms: div(index * 1000, @fps)}), "\n"] end)

    File.write!(Path.join(directory, "frames.jsonl"), lines)
  end
end
