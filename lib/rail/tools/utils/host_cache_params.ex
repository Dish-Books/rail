defmodule Rail.Tools.Utils.HostCacheParams do
  @moduledoc false

  import Rail.Tools.Utils.LoadSandboxConfig

  alias Rail.Projects.Schemas.Project
  alias Rail.Tools
  alias Rail.Tools.Schemas.SandboxConfig
  alias Rail.Tools.Schemas.SandboxContainer

  @doc """
  The `cache` call a Mac host gets for `project`: its iOS and Android toolchain commands, the commit its fetched default branch is
  at, which is the only commit `/sandbox/socket/host/archive` serves it, and the containers its `.rail/sandbox.yml` asks
  for there, which the commands may need, as a sandbox's do. nil for a project with no command, no fetched branch, or
  a `.rail/sandbox.yml` Rail cannot read, which no sandbox of it starts with either.
  """
  def host_cache_params(%Project{} = project) do
    with "" <> command <- Project.mac_cache_command(project),
         {sha, 0} <-
           Tools.run("git", ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{project.default_branch}"],
             cd: project.clone_path
           ),
         {:ok, %SandboxConfig{containers: containers}} <- load_sandbox_config(project) do
      %{
        project: project.id,
        commit: String.trim(sha),
        command: command,
        containers: Enum.map(containers, &SandboxContainer.to_host/1),
        ready_ms: Rail.sandbox_container_ready_ms()
      }
    else
      _none -> nil
    end
  end
end
