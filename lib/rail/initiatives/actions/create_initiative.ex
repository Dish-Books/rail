defmodule Rail.Initiatives.Actions.CreateInitiative do
  @moduledoc "A person's new initiative across one or more of their projects."
  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Creates the initiative spanning `projects` and broadcasts `{:initiatives_changed, project_id}` on `"initiatives"` for
  each. A project the scope cannot open is `{:error, :not_found}`.
  """
  def create_initiative(%Scope{} = scope, projects, attrs) when is_list(projects) do
    if Enum.all?(projects, fn %Project{id: id} -> Scope.can_access_project?(scope, id) end) do
      with {:ok, initiative} <-
             %Initiative{}
             |> Initiative.changeset(attrs)
             |> Initiative.projects_changeset(projects)
             |> Repo.insert() do
        for project <- initiative.projects,
            do: Phoenix.PubSub.broadcast(Rail.PubSub, "initiatives", {:initiatives_changed, project.id})

        {:ok, initiative}
      end
    else
      {:error, :not_found}
    end
  end
end
