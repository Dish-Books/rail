defmodule Rail.Users.Actions.Can do
  @moduledoc false

  alias Rail.Scope

  @tabs %{
    support: [:support],
    tester: [:testing, :issues],
    dev: [:overview, :support, :triage, :testing, :issues, :learnings, :sandboxes]
  }
  @all_tabs @tabs |> Map.values() |> List.flatten() |> Enum.uniq()

  def can?(scope, _action), do: Scope.admin?(scope)
  def can?(scope, :tasks, action) when action in [:merge, :approve], do: Scope.tech_lead?(scope)
  def can?(%Scope{system: true}, tab, :view) when tab in @all_tabs, do: true

  def can?(%Scope{user: %{roles: roles}}, tab, :view) when tab in @all_tabs and is_list(roles),
    do: Enum.any?(roles, &(tab in Map.get(@tabs, &1, [])))

  def can?(_scope, tab, :view) when tab in @all_tabs, do: false
  def can?(scope, _resource, _action), do: Scope.admin?(scope)
end
