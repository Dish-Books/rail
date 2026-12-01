defmodule Rail.Mcp.Utils.DeviceTake do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Where a demo on iOS or Android stands for `os_process`, the recorder's: `{:recording, folder, elapsed_ms}` while its
  device records a take, `{:idle, folder}` when none is, or nil for a recorder on web, whose take is the browser's.
  `folder` is its platform's demo folder, which holds the take's clock, captions and cuts.
  """
  def device_take(%Task{} = task, %OsProcess{platform: platform}) when platform in [:ios, :android] do
    folder = Task.platform_folder(task, "demo", platform)

    with {:ok, content} <- File.read(Path.join(folder, "take.json")),
         {:ok, %{"started_ms" => started}} when is_integer(started) <- Jason.decode(content) do
      {:recording, folder, System.system_time(:millisecond) - started}
    else
      _none -> {:idle, folder}
    end
  end

  def device_take(%Task{}, _web_or_none), do: nil
end
