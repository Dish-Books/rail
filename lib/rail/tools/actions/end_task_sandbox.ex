defmodule Rail.Tools.Actions.EndTaskSandbox do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools.HostSocket
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.Sandbox

  @doc """
  Ends `task`'s sandbox once its checkout is no longer wanted: its pod, if it has one, and its claim, and its user on
  every Mac it was lent. Nothing is synced first, since nothing of the checkout is kept. Returns `:ok`, also for a task
  that never had one. A Mac that is offline deletes the user when it next says hello.
  """
  def end_task_sandbox(%Task{id: task_id}) do
    for %Sandbox{} = sandbox <- Repo.all(from s in Sandbox, where: s.task_id == ^task_id and s.status != :ended) do
      KubeEngine.end_disk(sandbox)

      sandbox
      |> Sandbox.changeset(%{status: :ended, container_id: nil, token_hash: nil, ended_at: DateTime.utc_now()})
      |> Repo.update!()
    end

    now = DateTime.utc_now()
    grants = Repo.all(from g in MacGrant, where: g.task_id == ^task_id)
    Repo.update_all(from(g in MacGrant, where: g.task_id == ^task_id and is_nil(g.released_at)), set: [released_at: now])

    for host_id <- grants |> Enum.map(& &1.host_id) |> Enum.uniq(),
        do: HostSocket.tell(host_id, "delete", %{sandbox: task_id})

    Phoenix.PubSub.broadcast(Rail.PubSub, "sandboxes", :sandboxes_changed)
    :ok
  end
end
