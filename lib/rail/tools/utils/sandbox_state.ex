defmodule Rail.Tools.Utils.SandboxState do
  @moduledoc false

  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  @doc """
  Whether a process is still going: `:running`, `{:exited, exit_code, oom_killed?}`
  once its container has stopped, or `:gone` when there is nothing left to ask.

  A process beside Rail can only be asked whether it is alive, so it is never
  `:exited`. A Docker that cannot be reached reads as `:running`: a sandbox is not
  settled on the word of a socket that did not answer.
  """
  def sandbox_state(%OsProcess{runtime: :docker, container_id: id}) when is_binary(id) do
    case Docker.inspect_container(id) do
      {:ok, %{"State" => %{"Running" => true}}} -> :running
      {:ok, %{"State" => %{"ExitCode" => code} = state}} -> {:exited, code, state["OOMKilled"] == true}
      {:error, {:docker_api_error, 404, _body}} -> :gone
      {:error, _unreachable} -> :running
    end
  end

  # A Mac or k8s sandbox's process lives as long as its sandbox does: its host says when its user's runner went, and
  # reconciling when its pod did.
  def sandbox_state(%OsProcess{sandbox_id: sandbox_id, container_id: nil}) when is_binary(sandbox_id) do
    case Repo.get(Sandbox, sandbox_id) do
      %Sandbox{engine: engine} = sandbox when engine in [:mac, :k8s] ->
        if Sandbox.live?(sandbox), do: :running, else: :gone

      _docker_or_none ->
        :gone
    end
  end

  def sandbox_state(%OsProcess{os_pid: os_pid}) when is_integer(os_pid) and os_pid > 0 do
    if Tools.os_process_alive?(os_pid), do: :running, else: :gone
  end

  def sandbox_state(%OsProcess{}), do: :gone
end
