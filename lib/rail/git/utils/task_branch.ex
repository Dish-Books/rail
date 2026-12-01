defmodule Rail.Git.Utils.TaskBranch do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Task

  @doc """
  The name of `task`'s branch: its `branch_name`, or its id for a task made before branches were named.
  """
  def task_branch(%Task{branch_name: name}) when is_binary(name), do: name
  def task_branch(%Task{id: id}), do: id
end
