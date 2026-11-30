defmodule Rail.Initiatives.Utils.LockInitiative do
  @moduledoc "The rule for changing an initiative: the scope must open every project it spans."
  import Ecto.Query

  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Initiatives.Schemas.InitiativeProject
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Inside a transaction, locks the initiative and returns it with its project ids. Rolls back `:not_found` when it is gone
  or the scope opens none of its projects, and `:not_authorized` when the scope opens only some.
  """
  def lock_initiative(%Scope{} = scope, id) when is_binary(id) do
    initiative = Repo.one(from(i in Initiative, where: i.id == ^id, lock: "FOR UPDATE"))

    project_ids =
      if initiative,
        do: Repo.all(from(ip in InitiativeProject, where: ip.initiative_id == ^id, select: ip.project_id)),
        else: []

    cond do
      not Enum.any?(project_ids, &Scope.can_access_project?(scope, &1)) -> Repo.rollback(:not_found)
      not Enum.all?(project_ids, &Scope.can_access_project?(scope, &1)) -> Repo.rollback(:not_authorized)
      true -> {initiative, project_ids}
    end
  end
end
