defmodule Rail.Initiatives.Utils.CountTickets do
  @moduledoc "The percent-done figures, read with the initiatives rather than stored, and the scope's access rule."
  import Ecto.Query

  alias Rail.Initiatives.Schemas.InitiativeProject
  alias Rail.Issues.Schemas.Issue
  alias Rail.Scope

  @doc """
  Narrows a query of initiatives to those spanning one of the scope's projects and sets each one's `done_count` and
  `ticket_count` from the tickets the scope can open, in one grouped join that leaves Canceled tickets out. The join is
  the query's second binding.
  """
  def count_tickets(query, %Scope{} = scope) do
    joined =
      case Scope.project_ids(scope) do
        ids when is_list(ids) ->
          spanning = from(ip in InitiativeProject, where: ip.project_id in ^ids, select: ip.initiative_id)

          from(i in query,
            where: i.id in subquery(spanning),
            left_join: t in Issue,
            on: t.initiative_id == i.id and t.project_id in ^ids and t.state != ^:canceled
          )

        nil ->
          from(i in query, left_join: t in Issue, on: t.initiative_id == i.id and t.state != ^:canceled)
      end

    joined
    |> group_by([i], i.id)
    |> select_merge([_i, t], %{done_count: filter(count(t.id), t.state == ^:done), ticket_count: count(t.id)})
  end
end
