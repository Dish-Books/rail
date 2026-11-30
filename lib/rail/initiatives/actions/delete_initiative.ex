defmodule Rail.Initiatives.Actions.DeleteInitiative do
  @moduledoc "A person's delete of an initiative, which leaves its tickets with none."
  import Ecto.Query
  import Rail.Initiatives.Utils.LockInitiative

  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Issues.Schemas.Issue
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Deletes the initiative with its briefs; the database unlinks its tickets. Broadcasts on `"initiatives"` for each of its
  projects, and `{:issue_changed, id}` on `"issues"` for each ticket it held, so their pages drop its name. One spanning
  a project the scope cannot open is `{:error, :not_authorized}`.
  """
  def delete_initiative(%Scope{} = scope, %Initiative{id: id}) do
    # Locked first, so a ticket joining meanwhile waits on the row and then fails, rather than going unannounced.
    fn ->
      {_initiative, project_ids} = lock_initiative(scope, id)
      issue_ids = Repo.all(from(i in Issue, where: i.initiative_id == ^id, select: i.id))
      {1, _rows} = Repo.delete_all(from(i in Initiative, where: i.id == ^id))
      {project_ids, issue_ids}
    end
    |> Repo.transaction()
    |> case do
      {:ok, {project_ids, issue_ids}} ->
        for project_id <- project_ids,
            do: Phoenix.PubSub.broadcast(Rail.PubSub, "initiatives", {:initiatives_changed, project_id})

        for issue_id <- issue_ids, do: Phoenix.PubSub.broadcast(Rail.PubSub, "issues", {:issue_changed, issue_id})
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end
end
