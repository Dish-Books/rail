defmodule Rail.Tools.Utils.StopSandbox do
  @moduledoc false

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.DevtoolsBridge
  alias Rail.Tools.HostSocket
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.Sandbox

  @stop_grace_seconds 10

  @doc """
  Stops `sandbox`'s container, its Mac user's processes or its pod, and keeps its disk, its task's repo brought up to date with the checkout first so what
  Rail shows of the task stays true while nothing runs. Its token goes with it. Returns the stopped sandbox.
  """
  def stop_sandbox(%Sandbox{container_id: id} = sandbox) do
    _synced = Git.sync_checkout(Repo.get!(Task, sandbox.task_id))

    if sandbox.engine == :mac,
      do: HostSocket.call(sandbox.host_id, "stop", %{sandbox: sandbox.id, grace_ms: @stop_grace_seconds * 1000})

    if sandbox.engine == :k8s and is_binary(id) do
      DevtoolsBridge.stop(sandbox.id)
      _deleted = KubeEngine.stop(sandbox)
    end

    if sandbox.engine == :docker and is_binary(id) do
      # Its browser and Postgres live in its network namespace, which goes with it.
      for sidecar <- ["browser", "postgres"], do: Docker.remove_container("rail-#{sandbox.id}-#{sidecar}", force: true)
      DevtoolsBridge.stop(sandbox.id)
      _stopped = Docker.stop_container(id, @stop_grace_seconds)
      _removed = Docker.remove_container(id, force: true)
    end

    stopped =
      sandbox
      |> Sandbox.changeset(%{status: :stopped, container_id: nil, token_hash: nil, stopped_at: DateTime.utc_now()})
      |> Repo.update!()

    Phoenix.PubSub.broadcast(Rail.PubSub, "sandboxes", :sandboxes_changed)
    stopped
  end
end
