defmodule Rail.Tools.Actions.CaptureDeviceEvidence do
  @moduledoc """
  Saves a picture of the screen of the iOS simulator or Android emulator an agent's process drives, in its
  platform's QA folder under a name Rail chooses, as `capture_browser_evidence/4` does the browser's: `simctl io
  screenshot` or `adb exec-out screencap`, taken in the sandbox and brought to Rail's copy of the folder.
  """

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Captures the device of `os_process`'s platform as `name` and returns `{:ok, path, picture}`: the path relative to
  the task's QA folder, under the platform's own folder, which is what a finding's evidence cites, and the JPEG.
  `opts` takes the screen state's `:key`.
  """
  def capture_device_evidence(%OsProcess{platform: platform} = os_process, name, opts)
      when platform in [:ios, :android] do
    %OsProcess{task: %Task{scratch_path: scratch}} = os_process = Repo.preload(os_process, :task)

    file =
      case opts[:key] do
        "" <> key -> "#{platform}/screens/#{key}/#{System.os_time(:microsecond)}.jpg"
        nil -> "#{platform}/shots/#{slug(name)}-#{System.unique_integer([:positive])}.jpg"
      end

    path = Path.join([scratch, "qa", file])

    with {:ok, _output} <- Tools.run_device(os_process, "shot", file: path),
         :ok <- Tools.fetch_scratch_file(os_process.task, path, platform: platform),
         {:ok, picture} <- File.read(path) do
      {:ok, file, picture}
    end
  end

  defp slug(name) do
    case name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-") |> String.slice(0, 60) do
      "" -> "shot"
      slug -> slug
    end
  end
end
