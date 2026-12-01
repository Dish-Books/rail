defmodule Rail.Tools.Utils.LoadSandboxConfig do
  @moduledoc false

  alias Rail.Git
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools.Schemas.SandboxConfig

  @doc """
  Reads `project`'s `.rail/sandbox.yml` from its fetched default branch into `{:ok, config}`, one with no containers
  when the branch has no such file. A file that cannot be read or does not parse is `{:error, message}` naming the
  file, so a sandbox does not start without what the project asked for.
  """
  def load_sandbox_config(%Project{} = project) do
    path = SandboxConfig.path()

    case load(project, path) do
      {:ok, config} -> {:ok, config}
      {:error, message} -> {:error, "#{path}: #{message}"}
    end
  end

  defp load(project, path) do
    with {:ok, paths} <- Git.list_default_branch_files(project, Path.dirname(path)) do
      if path in paths, do: read(project, path), else: {:ok, %SandboxConfig{}}
    end
  end

  defp read(project, path) do
    with {:ok, text} <- Git.read_default_branch_file(project, path), do: SandboxConfig.parse(text)
  end
end
