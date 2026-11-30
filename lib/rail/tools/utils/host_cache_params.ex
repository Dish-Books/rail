defmodule Rail.Tools.Utils.HostCacheParams do
  @moduledoc false

  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @doc """
  The `cache` call a Mac host gets for `project`: its Mac setup command and the commit its fetched default branch is
  at, which is the only commit `/sandbox/socket/host/archive` serves it. nil for a project with no command or no
  fetched branch.
  """
  def host_cache_params(%Project{mac_setup_command: command}) when command in [nil, ""], do: nil

  def host_cache_params(%Project{} = project) do
    case Tools.run("git", ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{project.default_branch}"],
           cd: project.clone_path
         ) do
      {sha, 0} -> %{project: project.id, commit: String.trim(sha), command: project.mac_setup_command}
      {_output, _code} -> nil
    end
  end
end
