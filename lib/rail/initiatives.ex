defmodule Rail.Initiatives do
  @moduledoc """
  Context boundary for initiatives: a group of tickets across cycles, spanning one or more projects. Writes broadcast
  `{:initiatives_changed, project_id}` on `"initiatives"` for each project they touch.
  """

  use Rail.TracingDecorator

  alias Rail.Initiatives.Actions

  @decorate_all span()

  defdelegate list_initiatives(scope, opts \\ []), to: Actions.ListInitiatives
  defdelegate get_initiative(scope, id, opts \\ []), to: Actions.GetInitiative
  defdelegate create_initiative(scope, projects, attrs), to: Actions.CreateInitiative
  defdelegate update_initiative(scope, initiative, attrs), to: Actions.UpdateInitiative
  defdelegate set_initiative_projects(scope, initiative, projects), to: Actions.SetInitiativeProjects
  defdelegate delete_initiative(scope, initiative), to: Actions.DeleteInitiative
  defdelegate find_initiative(scope, name, opts \\ []), to: Actions.FindInitiative
  defdelegate create_update_brief(scope, initiative), to: Actions.CreateUpdateBrief
end
