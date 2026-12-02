defmodule Rail.Projects.Actions.SaveProjectSettings do
  @moduledoc false

  alias Rail.Projects
  alias Rail.Projects.Schemas.EnvFile
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  @doc """
  Saves `project` from its page: `attrs.project` with any `slack_channels`, then `attrs.env_file`'s rows when given.
  Returns `{:ok, %{project: project, env_file: nil | save_env_file's result}}`, or
  `{:error, %{project: changeset, env_file: changeset | nil}}` with nothing written.
  """
  def save_project_settings(scope, %Project{} = project, %{project: attrs, env_file: env_attrs}) do
    project = Repo.preload(project, :slack_channels, force: true)
    changeset = %{Project.changeset(project, attrs) | action: :update}
    env_changeset = env_attrs && %{EnvFile.changeset(%EnvFile{}, env_attrs) | action: :save}

    with true <- changeset.valid? and (env_changeset == nil or env_changeset.valid?),
         {:ok, saved} <- Projects.update_project(scope, project, attrs) do
      {:ok, %{project: saved, env_file: env_attrs && Projects.save_env_file(scope, saved, env_attrs)}}
    else
      false -> {:error, %{project: changeset, env_file: env_changeset}}
      {:error, %Ecto.Changeset{} = refused} -> {:error, %{project: refused, env_file: env_changeset}}
    end
  end
end
