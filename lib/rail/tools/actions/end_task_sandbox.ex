defmodule Rail.Tools.Actions.EndTaskSandbox do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.Sandbox

  @doc """
  Ends `task`'s sandbox once its checkout is no longer wanted: its container, if it has one, and its disks, or on a
  Mac its user and home. Nothing is synced first, since nothing of the checkout is kept. Returns `:ok`, also for a
  task that never had one.
  """
  def end_task_sandbox(%Task{id: task_id}) do
    for %Sandbox{} = sandbox <- Repo.all(from s in Sandbox, where: s.task_id == ^task_id and s.status != :ended) do
      # A host that is offline deletes its user when it next says hello and Rail has the sandbox ended.
      if sandbox.engine == :mac do
        _deleted = HostSocket.call(sandbox.host_id, "delete", %{sandbox: sandbox.id})
      else
        remove_docker(sandbox)
      end

      sandbox
      |> Sandbox.changeset(%{status: :ended, container_id: nil, token_hash: nil, ended_at: DateTime.utc_now()})
      |> Repo.update!()
    end

    Phoenix.PubSub.broadcast(Rail.PubSub, "sandboxes", :sandboxes_changed)
    :ok
  end

  # Its browser and its project's containers live only beside its container, in its network namespace. Its volumes are
  # found by its label, so one a container no longer in the project's .rail/sandbox.yml kept goes too.
  defp remove_docker(%Sandbox{} = sandbox) do
    if is_binary(sandbox.container_id) do
      Docker.remove_sidecars(sandbox.id)
      Docker.remove_container(sandbox.container_id, force: true)
    end

    _removed = Docker.remove_volume(sandbox.volume)
    _removed = Docker.remove_volume(Sandbox.scratch_volume(sandbox))
    Docker.remove_sandbox_volumes(sandbox.id)
  end
end
