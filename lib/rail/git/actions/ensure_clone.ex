defmodule Rail.Git.Actions.EnsureClone do
  @moduledoc false

  import Rail.Git.Utils.WithCloneLock

  alias Rail.Git
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @timeout_ms to_timeout(minute: 10)

  @doc """
  Returns `{:ok, clone_path}` for `project`'s clone on Rail's disk, cloning it from GitHub with the project's GitHub
  App token first when it is missing, or `{:error, reason}` when it could not be cloned. A clone already there is
  given at once, without waiting on a fetch or push that holds it.
  """
  def ensure_clone(%Project{} = project) do
    clone = Project.clone_path(project)

    if cloned?(clone) do
      {:ok, clone}
    else
      with_clone_lock(clone, fn -> if cloned?(clone), do: {:ok, clone}, else: clone(project, clone) end)
    end
  end

  defp cloned?(clone), do: File.exists?(Path.join(clone, ".git"))

  defp clone(%Project{github_repo: repo} = project, clone) do
    building = clone <> ".new"

    Git.with_credential_env(project, fn env ->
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
    end)
  end
end
