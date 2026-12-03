defmodule Rail.Tools.Actions.HostArchiveClone do
  @moduledoc false

  import Rail.Tools.Utils.HostCacheParams

  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  @doc """
  The clone a Mac host's archive of `project_id` at `commit` is made from, as `{:ok, clone_path}`, when `commit` is the
  one the project's fetched default branch is at and the project has an iOS or Android toolchain command: the archive is for building
  its cache, and serves nothing else. nil otherwise.
  """
  def host_archive_clone(project_id, commit) when is_binary(project_id) and is_binary(commit) do
    with %Project{active: true} = project <- Repo.get(Project, project_id),
         %{commit: ^commit} <- host_cache_params(project) do
      {:ok, Project.clone_path(project)}
    else
      _other -> nil
    end
  end
end
