defmodule Rail.Projects.Actions.SaveEnvFile do
  @moduledoc false

  alias Rail.Git
  alias Rail.Projects.Schemas.EnvFile
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  @doc """
  Saves the rows in `attrs` as `project`'s `.env`, announced on `"projects"`, then writes it into every set-up
  checkout of its tasks.

  Returns `{:ok, %{written: count, refused: [{checkout_path, message}]}}`, or `{:error, changeset}` with nothing
  saved when a row is wrong.
  """
  def save_env_file(_scope, %Project{} = project, attrs) do
    with {:ok, %EnvFile{} = env_file} <- %EnvFile{} |> EnvFile.changeset(attrs) |> Ecto.Changeset.apply_action(:save) do
      project = project |> Project.env_file_changeset(EnvFile.to_text(env_file)) |> Repo.update!()
      Phoenix.PubSub.broadcast(Rail.PubSub, "projects", {:project_changed, project.id})
      Git.copy_env_files(project)
    end
  end
end
