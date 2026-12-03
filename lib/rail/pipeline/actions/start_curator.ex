defmodule Rail.Pipeline.Actions.StartCurator do
  @moduledoc """
  Runs the project's curator on a task marked ready for review, resuming its conversation after the first pass.
  """

  import Rail.Pipeline.Utils.StartRoleRun
  import Rail.Pipeline.Utils.WithTaskLock

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Roles.Schemas.Role

  @doc """
  Starts `task`'s curator pass. Returns `{:ok, run}`, `{:error, :curator_running}` while its curator is mid-turn,
  or `:ok` when there is nothing to start.
  """
  def start_curator(%Task{id: task_id}) do
    task = Task |> Repo.get!(task_id) |> Repo.preload(:runs)

    with %Task{stage: :finalize, marked_ready_at: %DateTime{}, merged_at: nil} <- task,
         {:ok, %Role{} = role} <- Roles.get_role(project_id: task.project_id, stage: :curator),
         false <- curator_running?(task, role) && {:error, :curator_running} do
      with_task_lock(task_id, fn -> start(task_id, role) end)
    else
      {:error, :curator_running} = running -> running
      _moved_on_or_unconfigured -> :ok
    end
  end

  defp start(task_id, %Role{} = role) do
    task = Task |> Repo.get!(task_id) |> Repo.preload(runs: :role)

    with %Task{stage: :finalize, marked_ready_at: %DateTime{}, merged_at: nil} <- task,
         false <- curator_running?(task, role) && {:error, :curator_running} do
      start_role_run(task, role, new_pass: true)
    else
      {:error, :curator_running} = running -> running
      _moved_on -> :ok
    end
  end

  defp curator_running?(%Task{runs: runs}, %Role{id: role_id}),
    do: Enum.any?(runs, &(&1.role_id == role_id and Run.running?(&1)))
end
