defmodule Rail.Tools.Actions.EndTaskSandbox do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.HostSocket
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.Sandbox

  @doc """
  Ends `task`'s sandbox once its checkout is no longer wanted: its container, if it has one, and its disks, on a Mac
  its user and home, or on k8s its pod and claims. Nothing is synced first, since nothing of the checkout is kept.
  Returns `:ok`, also for a task that never had one.
  """
  def end_task_sandbox(%Task{id: task_id}) do
    for %Sandbox{} = sandbox <- Repo.all(from s in Sandbox, where: s.task_id == ^task_id and s.status != :ended) do
      # A host that is offline deletes its user when it next says hello and Rail has the sandbox ended.
      case sandbox.engine do
        :mac -> _deleted = HostSocket.call(sandbox.host_id, "delete", %{sandbox: sandbox.id})
        :k8s -> KubeEngine.end_disk(sandbox)
        :docker -> remove_docker(sandbox)
      end

      sandbox
      |> Sandbox.changeset(%{status: :ended, container_id: nil, token_hash: nil, ended_at: DateTime.utc_now()})
      |> Repo.update!()
    end

    Phoenix.PubSub.broadcast(Rail.PubSub, "sandboxes", :sandboxes_changed)
    :ok
  end

  # Its browser and Postgres live only beside its container, in its network namespace.
  defp remove_docker(%Sandbox{} = sandbox) do
    if is_binary(sandbox.container_id) do
      for sidecar <- ["browser", "postgres"],
          do: Docker.remove_container("rail-#{sandbox.id}-#{sidecar}", force: true)

      Docker.remove_container(sandbox.container_id, force: true)
    end

    _removed = Docker.remove_volume(sandbox.volume)
    _removed = Docker.remove_volume(Sandbox.scratch_volume(sandbox))
    _removed = Docker.remove_volume(Sandbox.postgres_volume(sandbox))
  end
end
