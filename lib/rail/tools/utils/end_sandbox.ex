defmodule Rail.Tools.Utils.EndSandbox do
  @moduledoc false

  alias Rail.Tools.RunnerSocket
  alias Rail.Tools.Schemas.OsProcess

  @kill_grace_ms 500

  @doc """
  Stops a process in its task's sandbox: TERM to its group, then KILL once `:grace_period` milliseconds have passed.
  The pod is the task's, and outlives the process.
  """
  def end_sandbox(%OsProcess{id: id, sandbox_id: sandbox_id}, opts) when is_binary(sandbox_id) do
    RunnerSocket.signal(sandbox_id, id, "TERM")

    case RunnerSocket.whereis(sandbox_id) do
      conn when is_pid(conn) ->
        Process.send_after(conn, {:signal, id, "KILL"}, Keyword.get(opts, :grace_period, @kill_grace_ms))

      nil ->
        :ok
    end

    :ok
  end

  def end_sandbox(%OsProcess{}, _opts), do: :ok
end
