defmodule Rail.Git.Actions.ReadDefaultBranchFile do
  @moduledoc false

  alias Rail.Git
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @doc """
  Reads `path` as it stands on `project`'s fetched `origin/<default_branch>`, so
  only what is merged and fetched is seen, never a task branch or the clone's own
  working tree, cloning the project first when Rail has no clone of it. Returns
  `{:ok, text}`, or `{:error, output}` for anything git could not clone or show.
  """
  def read_default_branch_file(%Project{} = project, path) when is_binary(path) do
    with {:ok, clone} <- Git.ensure_clone(project) do
      case Tools.run("git", ["show", "refs/remotes/origin/#{project.default_branch}:#{path}"],
             cd: clone,
             stderr_to_stdout: true
           ) do
        {text, 0} -> {:ok, text}
        {output, _code} -> {:error, String.trim(output)}
      end
    end
  end
end
