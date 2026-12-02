defmodule Rail.Mcp.Utils.RunToolDemoCut do
  @moduledoc """
  Marks where the recorder starts setting up for the next beat, on the recording's own clock.

  No timing rule tells setup from a beat's next step, so the recorder says when it starts, and a voiced encode
  leaves out what the page does from the cut to the next caption.
  """

  import Rail.Mcp.Utils.DeviceTake

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DemoBeat
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools
  alias Rail.Tools.BrowserRecorder

  @doc """
  Stamps a cut at the recording's current position and says where it landed.
  """
  def run_tool_demo_cut(%Task{} = task, _arguments, opts) do
    taken =
      case device_take(task, opts[:os_process]) do
        {:recording, platform, elapsed_ms} -> {platform, elapsed_ms}
        {:idle, _platform} -> nil
        nil -> with pid when is_pid(pid) <- Tools.get_browser_recording(task), do: {:web, pid}
      end

    case taken do
      {platform, clock} ->
        at_ms = if is_pid(clock), do: BrowserRecorder.elapsed_ms(clock), else: clock
        {:ok, _demo} = Pipeline.save_demo_cut(task, platform, at_ms)

        {:ok,
         "Cut at #{DemoBeat.stamp(at_ms)}. What the page does from here to your next caption is left out of the video."}

      nil ->
        {:refused, "Nothing is recording, so there is nothing to cut. Call demo_start first."}
    end
  end
end
