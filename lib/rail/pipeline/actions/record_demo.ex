defmodule Rail.Pipeline.Actions.RecordDemo do
  @moduledoc """
  Re-record on a demo the branch has moved past: starts the demo recorder on HEAD, a run of its own. Refused
  while anything works on the task, so two clicks record once.
  """

  import Rail.Pipeline.Utils.StartRoleRun

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Scope

  @doc """
  Starts the demo recorder on `task` for the scope's user, on `platform` for iOS's or Android's demo. Returns `{:ok, run}` as it now stands, or
  `{:error, reason}` for a project the scope cannot open, a task not at Review, one something works on, one whose
  workflow turned the demo off, or a project with no demo role.
  """
  def record_demo(%Scope{} = scope, %Task{} = task, platform \\ nil) do
    task = Task |> Repo.get!(task.id) |> Repo.preload([:issue, runs: :role])

    with true <- Scope.can_access_project?(scope, task.project_id) || {:error, :not_found},
         :ok <- recordable(task),
         {:ok, role} <- Roles.get_role(project_id: task.project_id, stage: :demo) do
      start_role_run(task, role, fresh: true, platform: platform)
    else
      {:error, :role_not_found} -> {:error, :not_found}
      {:error, _reason} = refused -> refused
    end
  end

  defp recordable(%Task{stage: stage}) when stage != :review, do: {:error, {:invalid_stage, stage}}

  defp recordable(%Task{} = task) do
    cond do
      Issue.skips_step?(task.issue, :demo) -> {:error, {:step_off, :demo}}
      Task.running?(task) -> {:error, :stage_running}
      true -> :ok
    end
  end
end
