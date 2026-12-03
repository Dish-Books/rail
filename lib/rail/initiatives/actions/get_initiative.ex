defmodule Rail.Initiatives.Actions.GetInitiative do
  @moduledoc "One initiative a scope can open, with its progress, projects, tickets and update briefs."
  import Ecto.Query
  import Rail.Initiatives.Utils.CountTickets

  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Issues.Schemas.Issue
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Reads the initiative with its projects, the tickets the scope can open by project then number, and its briefs newest
  first. Options: `:preload`, what each ticket needs. One spanning no project the scope can open is `{:error, :not_found}`.
  """
  def get_initiative(%Scope{} = scope, id, opts \\ []) when is_binary(id) do
    readable =
      case Scope.project_ids(scope) do
        ids when is_list(ids) -> from(t in Issue, where: t.project_id in ^ids)
        nil -> Issue
      end

    tickets =
      readable
      |> order_by([t], asc: t.project_id, asc: t.number)
      |> preload(^Keyword.get(opts, :preload, []))

    case from(i in Initiative, where: i.id == ^id) |> count_tickets(scope) |> Repo.one() do
      %Initiative{} = initiative -> {:ok, Repo.preload(initiative, [:projects, comments: :author_user, issues: tickets])}
      nil -> {:error, :not_found}
    end
  end
end
