defmodule Rail.Git.Actions.FetchDefaultBranch do
  @moduledoc false

  import Rail.Git.Utils.WithCloneLock

  alias Rail.Git
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @timeout_ms to_timeout(minute: 5)

  @doc """
  Fetches `project`'s default branch from `origin` into its clone, cloning it first when it is missing, with the same
  credentials Rail pushes with, moves the clone's local branch of that name to it, and brings `target` up to it: a
  task's repository (`Rail.Git.copy_default_branch/2`), or nothing more for `:clone`.
  """
  def fetch_default_branch(%Project{} = project, target) do
    with {:ok, clone} <- Git.ensure_clone(project) do
      Git.with_credential_env(project, &fetch(project, clone, target, &1))
    end
  end

  defp fetch(%Project{} = project, clone, target, env) do
    fetch = fn ->
      fetched =
        Tools.run("git", ["fetch", "origin", project.default_branch],
          cd: clone,
          env: env,
          stderr_to_stdout: true,
          timeout: @timeout_ms
        )

      if match?({_output, 0}, fetched), do: follow_origin(clone, project.default_branch)
      fetched
    end

    case with_clone_lock(clone, fetch) do
      {_output, 0} -> if target == :clone, do: :ok, else: Git.copy_default_branch(project, target)
      # coveralls-ignore-next-line (a fetch that runs for five minutes)
      {:error, :timeout} -> {:error, "The fetch was still running after five minutes, so it was stopped."}
      {output, code} when is_binary(output) and is_integer(code) -> {:error, String.trim(output)}
      # coveralls-ignore-next-line (git itself could not be started)
      {:error, reason} -> {:error, reason}
    end
  end

  defp follow_origin(clone_path, branch) do
    Tools.run("git", ["checkout", "--quiet", "--detach"], cd: clone_path, stderr_to_stdout: true)
    Tools.run("git", ["branch", "--force", branch, "origin/#{branch}"], cd: clone_path, stderr_to_stdout: true)
  end
end
