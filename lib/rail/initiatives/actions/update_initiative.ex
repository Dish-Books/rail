defmodule Rail.Initiatives.Actions.UpdateInitiative do
  @moduledoc "A person's change to an initiative's name, notes or expected date."
  import Rail.Initiatives.Utils.LockInitiative

  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Writes `attrs` over the initiative as it now reads and broadcasts `{:initiatives_changed, project_id}` on
  `"initiatives"` for each of its projects. Returns it as written; one deleted meanwhile is `{:error, :not_found}`, and
  one spanning a project the scope cannot open is `{:error, :not_authorized}`.
  """
  def update_initiative(%Scope{} = scope, %Initiative{id: id}, attrs) do
    fn ->
      {current, project_ids} = lock_initiative(scope, id)

      case current |> Initiative.changeset(attrs) |> Repo.update() do
        {:ok, updated} -> {updated, project_ids}
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end
    |> Repo.transaction()
    |> case do
      {:ok, {updated, project_ids}} ->
        for project_id <- project_ids,
            do: Phoenix.PubSub.broadcast(Rail.PubSub, "initiatives", {:initiatives_changed, project_id})

        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
