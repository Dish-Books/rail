defmodule Rail.Tools.Actions.GetSandboxFile do
  @moduledoc false

  import Rail.Tools.Utils.RunningSandbox

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools.RunnerSocket

  @doc """
  Reads the file at `path` in `task`'s sandbox, streamed over its socket. Returns `{:ok, data}`, `{:error, :missing}`
  when there is no such file, `{:error, :not_running}`, or `{:error, reason}`.
  """
  def get_sandbox_file(%Task{} = task, path) when is_binary(path) do
    dest = Path.join(System.tmp_dir!(), "rail-sandbox-file-#{System.unique_integer([:positive])}")

    with {:ok, sandbox_id} <- running_sandbox(task),
         :ok <- RunnerSocket.get_file(sandbox_id, path, dest) do
      try do
        File.read(dest)
      after
        File.rm(dest)
      end
    end
  end
end
