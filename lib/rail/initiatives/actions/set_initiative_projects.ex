defmodule Rail.Initiatives.Actions.SetInitiativeProjects do
  @moduledoc "A person's change to which projects an initiative spans."
  import Ecto.Query
  import Rail.Initiatives.Utils.LockInitiative

  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Issues.Schemas.Issue
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Makes `projects` the ones the initiative spans, at least one. Tickets of a project it drops leave the initiative.
  Broadcasts `{:initiatives_changed, project_id}` on `"initiatives"` for each project before and after, and
  `{:issue_changed, id}` on `"issues"` for each ticket that left. The scope must open every project, old and new, or it is
  `{:error, :not_authorized}`; one deleted meanwhile is `{:error, :not_found}`.
  """
  def set_initiative_projects(%Scope{} = scope, %Initiative{id: id}, projects) when is_list(projects) do
    fn ->
      {current, old_ids} = lock_initiative(scope, id)
      new_ids = Enum.map(projects, fn %Project{id: project_id} -> project_id end)

      if not Enum.all?(new_ids, &Scope.can_access_project?(scope, &1)), do: Repo.rollback(:not_authorized)

      updated =
        case current |> Repo.preload(:projects) |> Initiative.projects_changeset(projects) |> Repo.update() do
          {:ok, updated} -> updated
          {:error, changeset} -> Repo.rollback(changeset)
        end

      {_count, left_ids} =
        Repo.update_all(
          from(t in Issue, where: t.initiative_id == ^id and t.project_id not in ^new_ids, select: t.id),
          set: [initiative_id: nil, updated_at: DateTime.utc_now()]
        )

      {updated, Enum.uniq(old_ids ++ new_ids), left_ids}
    end
    |> Repo.transaction()
    |> case do
      {:ok, {updated, project_ids, left_ids}} ->
        for project_id <- project_ids,
            do: Phoenix.PubSub.broadcast(Rail.PubSub, "initiatives", {:initiatives_changed, project_id})

        for issue_id <- left_ids, do: Phoenix.PubSub.broadcast(Rail.PubSub, "issues", {:issue_changed, issue_id})
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
