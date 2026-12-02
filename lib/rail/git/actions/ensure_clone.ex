defmodule Rail.Git.Actions.EnsureClone do
  @moduledoc false

  import Rail.Git.Utils.WithCloneLock

  alias Rail.Git
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @timeout_ms to_timeout(minute: 10)

  @doc """
  Returns `{:ok, clone_path}` for `project`'s clone on Rail's disk, cloning it from GitHub with the project's GitHub
  App token first when it is missing, or `{:error, reason}` when it could not be cloned.
  """
  def ensure_clone(%Project{} = project) do
    clone = Project.clone_path(project)

    with_clone_lock(clone, fn ->
      if File.exists?(Path.join(clone, ".git")), do: {:ok, clone}, else: clone(project, clone)
    end)
  end

  defp clone(%Project{github_repo: repo} = project, clone) do
    building = clone <> ".new"

    with {:ok, env} <- Git.credential_env(project) do
      File.rm_rf!(building)
      File.mkdir_p!(Path.dirname(clone))
      url = "#{Rail.github_git_url()}/#{repo}.git"

      case Tools.run("git", ["clone", "--quiet", url, building], env: env, stderr_to_stdout: true, timeout: @timeout_ms) do
        {_output, 0} ->
          File.rm_rf!(clone)
          File.rename!(building, clone)
          {:ok, clone}

        {output, _code} when is_binary(output) ->
          File.rm_rf!(building)
          {:error, String.trim(output)}

        # coveralls-ignore-start (a clone that runs for ten minutes, or a git that cannot be started)
        {:error, reason} ->
          File.rm_rf!(building)

          if reason == :timeout,
            do: {:error, "The clone was still running after ten minutes, so it was stopped."},
            else: {:error, reason}

          # coveralls-ignore-stop
      end
    end
  end
end
