defmodule Rail.Pipeline.Actions.AddTaskPlatform do
  @moduledoc """
  A person adds a platform a task spans that its plan and its diff do not show, such as an API change both apps
  need checked. From then on its CI, QA and demo run on that platform too.
  """

  import Rail.Pipeline.Utils.RefreshTaskPlatforms

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Adds `platform` to `task`'s for the scope's user. Returns `{:ok, task}` as it now stands, or `{:error, :not_found}`
  for a task the scope cannot open.
  """
  def add_task_platform(%Scope{} = scope, %Task{} = task, platform) when platform in [:web, :ios, :android] do
    with %Task{} = task <- Repo.get(Task, task.id) || {:error, :not_found},
         true <- Scope.can_access_project?(scope, task.project_id) || {:error, :not_found} do
      {:ok, added} =
        task
        |> Task.changeset(%{added_platforms: Enum.uniq([platform | task.added_platforms])})
        |> Repo.update()

      {:ok, refresh_task_platforms(added)}
    end
  end
end
