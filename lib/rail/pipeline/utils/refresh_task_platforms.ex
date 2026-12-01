defmodule Rail.Pipeline.Utils.RefreshTaskPlatforms do
  @moduledoc false

  import Rail.Pipeline.Utils.BroadcastPipelineChanged
  import Rail.Pipeline.Utils.PathPlatforms

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.ImplementationPlan
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  @doc """
  Works `task`'s platforms out again and saves them: what its plans' cards name, what its diff touches, and what a
  person added. A task with none of those is web's. Returns the task as saved.
  """
  def refresh_task_platforms(%Task{} = task) do
    %Project{} = project = Repo.get!(Project, task.project_id)

    planned =
      path_platforms(
        project,
        for(%Round{plan: "" <> plan} <- Pipeline.list_rounds(task), path <- card_paths(plan), do: path)
      )

    touched =
      case Task.worktree_present?(task) && Git.list_diff_paths(task, :base) do
        {:ok, paths} -> path_platforms(project, paths)
        _none -> []
      end

    found = planned ++ touched ++ task.added_platforms
    platforms = if found == [], do: [:web], else: Enum.filter([:web, :ios, :android], &(&1 in found))

    if {planned, platforms} == {task.planned_platforms, task.platforms} do
      task
    else
      {:ok, saved} = task |> Task.changeset(%{planned_platforms: planned, platforms: platforms}) |> Repo.update()
      broadcast_pipeline_changed(saved)
    end
  end

  defp card_paths(plan) do
    case ImplementationPlan.build_sheet(plan) do
      %{cards: [_first | _rest] = cards} -> Enum.map(cards, & &1.path)
      _unlaid -> []
    end
  end
end
