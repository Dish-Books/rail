defmodule Rail.Tools.Actions.FetchScratchFile do
  @moduledoc false

  import Rail.Tools.Utils.RunningSandbox

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools.RunnerSocket

  @doc """
  Brings the file an agent wrote at `path`, in `task`'s scratch folder, into Rail's own copy of that folder, so what
  Rail reads from there next is what the agent left: a sandbox's scratch folder is on its own disk. Returns `:ok`,
  `{:error, :missing}` when the sandbox has no such file, or `{:error, reason}`.
  """
  def fetch_scratch_file(%Task{scratch_path: scratch} = task, path, _opts \\ []) when is_binary(path) do
    if String.starts_with?(path, scratch <> "/") do
      with {:ok, sandbox_id} <- running_sandbox(task), do: RunnerSocket.get_file(sandbox_id, path, path)
    else
      {:error, :outside_scratch}
    end
  end
end
