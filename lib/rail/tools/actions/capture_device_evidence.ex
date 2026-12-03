defmodule Rail.Tools.Actions.CaptureDeviceEvidence do
  @moduledoc """
  Takes a picture of the screen of the iOS simulator or Android emulator an agent's process drives, at a path in its
  platform's QA folder Rail chooses, as `capture_browser_evidence/3` does the browser's: `simctl io screenshot` or
  `adb exec-out screencap`, taken in the sandbox and read back over its socket.
  """

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Captures the device of `os_process`'s platform as `name` and returns `{:ok, path, picture, picture}`, as
  `capture_browser_evidence/3` does: the path relative to the task's QA folder, under the platform's own folder,
  which is what a finding's evidence cites, and the JPEG, which is also the copy to show. `opts` takes the screen
  state's `:key`.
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
         {:ok, picture} <- Tools.get_sandbox_file(os_process.task, path) do
      {:ok, file, picture, picture}
    end
  end

  defp slug(name) do
    case name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-") |> String.slice(0, 60) do
      "" -> "shot"
      slug -> slug
    end
  end
end
