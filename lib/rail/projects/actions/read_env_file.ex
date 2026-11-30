defmodule Rail.Projects.Actions.ReadEnvFile do
  @moduledoc false

  alias Rail.Projects.Schemas.EnvFile
  alias Rail.Projects.Schemas.Project

  @doc """
  `{:ok, env_file}` of the variables `project`'s sandbox env sets: what each task's checkout gets in its `.env`.
  """
  def read_env_file(_scope, %Project{sandbox_env: text}), do: {:ok, EnvFile.from_text(text || "")}
end
