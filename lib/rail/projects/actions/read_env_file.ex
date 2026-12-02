defmodule Rail.Projects.Actions.ReadEnvFile do
  @moduledoc false

  import Ecto.Query

  alias Rail.Projects.Schemas.EnvFile
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  @doc "`{:ok, env_file}` of the variables `project`'s `.env` sets, as Rail last saved it."
  def read_env_file(_scope, %Project{id: project_id}) do
    text = Repo.one!(from p in Project, where: p.id == ^project_id, select: p.env_file)
    {:ok, EnvFile.from_text(text || "")}
  end
end
