defmodule Rail.Pipeline.Actions.CheckMarkReady do
  @moduledoc """
  Whether a task can be marked ready as it stands: at Finalize, with a pull request, no agent but the curator at work,
  and no fix plan waiting on approval. Marking asks this, and so do the pages that offer it.
  """

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Returns `:ok`, or `{:error, reason}`: `{:invalid_stage, stage}`, `:no_pull_request`, `:stage_running` while an agent
  other than the curator works, or `:fix_plan_waiting`. Loads the task's runs and roles where the caller has not.
  """
  def check_mark_ready(%Task{} = task) do
    task = Repo.preload(task, runs: :role)

    cond do
      task.stage != :finalize -> {:error, {:invalid_stage, task.stage}}
      is_nil(task.pr_number) -> {:error, :no_pull_request}
      Task.running?(task) -> {:error, :stage_running}
      match?(%FixPlan{approved_at: nil}, Pipeline.read_fix_plan(task)) -> {:error, :fix_plan_waiting}
      true -> :ok
    end
  end
end
