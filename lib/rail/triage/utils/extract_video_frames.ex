defmodule Rail.Triage.Utils.ExtractVideoFrames do
  @moduledoc false

  alias Rail.Tools

  @most_frames 60
  @most_per_second 2
  @timeout to_timeout(minute: 2)

  @doc """
  Writes up to #{@most_frames} frames of `video` into `dir`, spread evenly over it and at most #{@most_per_second}
  a second, as JPEGs no wider than 1280 pixels. Returns `{:ok, [{path, at_ms}]}` in order, or `{:error, reason}`
  when ffmpeg cannot read the video or is not installed.
  """
  def extract_video_frames(video, dir) do
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    with {:ok, seconds} <- duration(video),
         per_second = per_second(seconds),
         :ok <- frames(video, dir, per_second) do
      case dir |> File.ls!() |> Enum.sort() do
        [] ->
          {:error, :no_frames}

        files ->
          timed = Enum.with_index(files, fn file, n -> {Path.join(dir, file), round(n * 1000 / per_second)} end)
          {:ok, timed}
      end
    end
  end

  defp duration(video) do
    args = ["-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", video]

    with {output, 0} <- Tools.run("ffprobe", args, stderr_to_stdout: true, timeout: @timeout),
         {seconds, _rest} when seconds > 0 <- output |> String.trim() |> Float.parse() do
      {:ok, seconds}
    else
      {:error, reason} -> {:error, reason}
      _unreadable -> {:error, :unreadable}
    end
  end

  defp per_second(seconds), do: min(@most_per_second, @most_frames / seconds)

  defp frames(video, dir, per_second) do
    args = [
      "-v",
      "error",
      "-y",
      "-i",
      video,
      "-vf",
      "fps=#{:erlang.float_to_binary(per_second / 1, decimals: 4)},scale='min(1280,iw)':-2",
      "-frames:v",
      to_string(@most_frames),
      "-q:v",
      "4",
      Path.join(dir, "%04d.jpg")
    ]

    case Tools.run("ffmpeg", args, stderr_to_stdout: true, timeout: @timeout) do
      {:error, reason} -> {:error, reason}
      {_output, 0} -> :ok
      {output, _failed} -> {:error, {:ffmpeg, String.trim(output)}}
    end
  end
end
