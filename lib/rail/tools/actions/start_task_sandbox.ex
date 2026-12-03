defmodule Rail.Tools.Actions.StartTaskSandbox do
  @moduledoc false

  import Rail.Tools.Utils.StartSandbox

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools.Schemas.OsProcess

  @doc """
  Gives `task` a pod with nothing to run in it, on the claim it keeps, for when Rail needs what only its disk holds. A
  live one is kept as it is, and an idle one stops as any other does. Returns `{:ok, sandbox}` or `{:error, reason}`.
  """
  def start_task_sandbox(%Task{} = task),
    do: start_sandbox(%OsProcess{task_id: task.id, task: Repo.preload(task, :project)})
end
