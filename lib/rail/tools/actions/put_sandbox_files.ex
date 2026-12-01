defmodule Rail.Tools.Actions.PutSandboxFiles do
  @moduledoc false

  import Rail.Tools.Utils.RunningSandbox

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools.RunnerSocket

  @doc """
  Writes `files`, each `%{path: path, data: binary, mode: mode}`, into `task`'s sandbox, streamed over its socket.
  Returns `:ok`, `{:error, :not_running}`, or `{:error, reason}`.
  """
  def put_sandbox_files(%Task{} = task, files) when is_list(files) do
    with {:ok, sandbox_id} <- running_sandbox(task), do: RunnerSocket.put_files(sandbox_id, files)
  end
end
