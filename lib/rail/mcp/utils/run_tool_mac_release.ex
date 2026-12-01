defmodule Rail.Mcp.Utils.RunToolMacRelease do
  @moduledoc """
  Gives back the Mac the calling agent's turn holds, so another task may use it: its key stops working, and what the
  task left running on it stops. The task's user and files there stay for its next `mac_connect`.
  """

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools

  @doc "Releases the Mac `task`'s calling turn holds."
  def run_tool_mac_release(%Task{}, _arguments, opts) do
    :ok = Tools.release_mac(Keyword.fetch!(opts, :os_process))
    {:ok, "The Mac is released."}
  end
end
