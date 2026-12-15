defmodule Rail.Projects do
  @moduledoc false

  use Rail.PermissionsDecorator
  use Rail.TracingDecorator

  alias Rail.Projects.Actions

  @decorate_all span()

  @decorate can?(resource: :projects, action: :create)
  defdelegate create_project(scope, attrs), to: Actions.CreateProject

  defdelegate list_projects(scope), to: Actions.ListProjects

  defdelegate find_project(scope, key_or_name), to: Actions.FindProject

  defdelegate get_project(id), to: Actions.GetProject

  @decorate can?(resource: :projects, action: :update)
  defdelegate update_project(scope, project, attrs), to: Actions.UpdateProject

  @decorate can?(resource: :projects, action: :update)
  defdelegate save_project_settings(scope, project, attrs), to: Actions.SaveProjectSettings

  @decorate can?(resource: :projects, action: :update)
  defdelegate read_env_file(scope, project), to: Actions.ReadEnvFile

  @decorate can?(resource: :projects, action: :update)
  defdelegate save_env_file(scope, project, attrs), to: Actions.SaveEnvFile

  defdelegate list_slack_workspaces(), to: Actions.ListSlackWorkspaces

  defdelegate get_slack_workspace(by), to: Actions.GetSlackWorkspace

  @decorate can?(resource: :slack_workspace, action: :create)
  defdelegate create_slack_workspace(scope, attrs), to: Actions.CreateSlackWorkspace

  @decorate can?(resource: :slack_workspace, action: :update)
  defdelegate update_slack_workspace(scope, workspace, attrs), to: Actions.UpdateSlackWorkspace

  defdelegate get_slack_channel(by), to: Actions.GetSlackChannel

  defdelegate list_slack_channels(project), to: Actions.ListSlackChannels
end
