defmodule Rail.Issues.Actions.SetIssueInitiative do
  @moduledoc "A person's move of an issue into an initiative spanning its project, or out of its initiative."

  import Ecto.Query

  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Initiatives.Schemas.InitiativeProject
  alias Rail.Issues.Schemas.Issue
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Puts `issue` in the initiative `initiative_id` names, or in none for nil, leaving its parent and cycle alone.
  Broadcasts `{:issue_changed, issue_id}` on `"issues"` and `{:initiatives_changed, project_id}` on `"initiatives"`.
  Returns the issue as it now reads, unwritten when it already has that initiative.
  """
  def set_issue_initiative(%Scope{} = scope, %Issue{id: id, project_id: project_id}, initiative_id) do
    fn ->
      current = Repo.one(from(i in Issue, where: i.id == ^id and i.project_id == ^project_id))

      # Shared lock, so the initiative cannot drop this project, or be deleted, until the ticket has joined.
      initiative =
        initiative_id &&
          Repo.one(
            from(i in Initiative,
              join: ip in InitiativeProject,
              on: ip.initiative_id == i.id and ip.project_id == ^project_id,
              where: i.id == ^initiative_id,
              lock: "FOR SHARE OF i0"
            )
          )

      cond do
        is_nil(current) or not Scope.can_access_project?(scope, project_id) -> Repo.rollback(:not_found)
        is_binary(initiative_id) and is_nil(initiative) -> Repo.rollback(:not_found)
        current.initiative_id == initiative_id -> {:unchanged, current}
        true -> {:changed, current |> Issue.tracker_changeset(%{initiative_id: initiative_id}) |> Repo.update!()}
      end
    end
    |> Repo.transaction()
    |> case do
      {:ok, {:unchanged, issue}} ->
        {:ok, issue}

      {:ok, {:changed, issue}} ->
        Phoenix.PubSub.broadcast(Rail.PubSub, "issues", {:issue_changed, id})
        Phoenix.PubSub.broadcast(Rail.PubSub, "initiatives", {:initiatives_changed, project_id})
        {:ok, issue}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
