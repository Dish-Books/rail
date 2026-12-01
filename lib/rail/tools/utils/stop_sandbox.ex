defmodule Rail.Tools.Utils.StopSandbox do
  @moduledoc false

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools.DevtoolsBridge
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.Sandbox

  @doc """
  Deletes `sandbox`'s pod and keeps its claim, its task's repo brought up to date with the checkout first so what Rail
  shows of the task stays true while nothing runs. Its token goes with it. `note` says why, when it is not just idle.
  Returns the stopped sandbox.
  """
  def stop_sandbox(%Sandbox{} = sandbox, note \\ nil) do
    _synced = Git.sync_checkout(Repo.get!(Task, sandbox.task_id))
    DevtoolsBridge.stop(sandbox.id)
    _deleted = KubeEngine.stop(sandbox)

    stopped =
      sandbox
      |> Sandbox.changeset(%{
        status: :stopped,
        container_id: nil,
        token_hash: nil,
        note: note,
        stopped_at: DateTime.utc_now()
      })
      |> Repo.update!()

    Phoenix.PubSub.broadcast(Rail.PubSub, "sandboxes", :sandboxes_changed)
    stopped
  end
end
