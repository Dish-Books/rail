defmodule Rail.Tools.Utils.RunningSandbox do
  @moduledoc false

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools.Schemas.Sandbox

  @doc "The id of `task`'s sandbox while its runner has checked the task out, or `{:error, :not_running}`."
  def running_sandbox(%Task{id: task_id}) do
    case Repo.one(from s in Sandbox, where: s.task_id == ^task_id and s.status == :running, select: s.id, limit: 1) do
      sandbox_id when is_binary(sandbox_id) -> {:ok, sandbox_id}
      nil -> {:error, :not_running}
    end
  end
end
