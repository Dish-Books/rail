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
  def can?(%Scope{user: %{role: role}}, tab, :view) when tab in @all_tabs, do: tab in Map.get(@tabs, role, [])
  def can?(_scope, tab, :view) when tab in @all_tabs, do: false
  def can?(scope, _resource, _action), do: Scope.admin?(scope)
end
