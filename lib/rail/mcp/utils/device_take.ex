defmodule Rail.Mcp.Utils.DeviceTake do
  @moduledoc false

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Where a demo on iOS or Android stands for `os_process`, the recorder's: `{:recording, platform, elapsed_ms}` while
  its device records a take, `{:idle, platform}` when none is, or nil for a recorder on web, whose take is the
  browser's.
  """
  def device_take(%Task{} = task, %OsProcess{platform: platform}) when platform in [:ios, :android] do
    case Pipeline.get_demo(task, platform) do
      %Demo{take_started_at: %DateTime{} = started} ->
        {:recording, platform, DateTime.diff(DateTime.utc_now(), started, :millisecond)}

      _none ->
        {:idle, platform}
    end
  end

  def device_take(%Task{}, _web_or_none), do: nil
end
