defmodule Rail.Projects.Actions.SaveEnvFile do
  @moduledoc false

  alias Rail.Git
  alias Rail.Projects.Schemas.EnvFile
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  @doc """
  Keeps the rows in `attrs` as `project`'s sandbox env, then writes them into every set-up checkout's `.env`.

  Returns `{:ok, %{written: count, refused: [{worktree_path, message}]}}`, or `{:error, changeset}` with nothing
  saved when a row is wrong.
  """
  def save_env_file(_scope, %Project{} = project, attrs) do
    with {:ok, %EnvFile{} = env_file} <- %EnvFile{} |> EnvFile.changeset(attrs) |> Ecto.Changeset.apply_action(:save) do
      saved = project |> Project.sandbox_env_changeset(EnvFile.to_text(env_file)) |> Repo.update!()
      Git.save_env_file(saved)
    end
  end
end
