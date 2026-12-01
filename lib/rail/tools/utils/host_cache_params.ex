defmodule Rail.Tools.Utils.HostCacheParams do
  @moduledoc false

  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @doc """
  The `cache` call a Mac host gets for `project`: its iOS and Android toolchain commands and the commit its fetched default branch is
  at, which is the only commit `/sandbox/socket/host/archive` serves it. nil for a project with no command or no
  fetched branch.
  """
  def host_cache_params(%Project{} = project) do
    with "" <> command <- Project.mac_cache_command(project),
         {sha, 0} <-
           Tools.run("git", ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{project.default_branch}"],
             cd: project.clone_path
           ) do
      %{project: project.id, commit: String.trim(sha), command: command}
    else
      _none -> nil
    end
  end
end
