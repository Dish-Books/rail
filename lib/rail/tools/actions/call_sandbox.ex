defmodule Rail.Tools.Actions.CallSandbox do
  @moduledoc false

  import Rail.Tools.Utils.RunningSandbox

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools.RunnerSocket

  @timeout_ms to_timeout(minute: 5)

  @doc """
  Calls `method` with `params` on the runner of `task`'s sandbox, as docs/sandbox-socket.md lists them, and waits for
  its reply. Takes `:timeout` in milliseconds, five minutes by default. Returns `{:ok, result}`, `{:error, error}` as
  the runner said it, `{:error, :not_running}` when the task's sandbox has no checked-out pod connected, or
  `{:error, :timeout}`.
  """
  def call_sandbox(%Task{} = task, method, params, opts \\ []) when is_binary(method) and is_map(params) do
    with {:ok, sandbox_id} <- running_sandbox(task),
         do: RunnerSocket.call(sandbox_id, method, params, Keyword.get(opts, :timeout, @timeout_ms))
  end
end
