defmodule Rail.Git.Actions.CloneDefaultBranch do
  @moduledoc false

  import Rail.Git.Utils.WithCloneLock

  alias Rail.Git
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @doc """
  Checks out `origin/<default branch>` at `checkout_path` with no branch, in a clone of the project's clone, for a pass
  that reads the code as it stands and writes nothing back. Whatever an earlier pass left at the path is removed first.
  """
  def clone_default_branch(%Project{clone_path: repo_path, default_branch: branch} = project, checkout_path)
      when is_binary(checkout_path) do
    with :ok <- Git.fetch_default_branch(project, repo_path),
         :ok <- Git.remove_clone(repo_path, checkout_path) do
      File.mkdir_p!(Path.dirname(checkout_path))
      args = ["clone", "--quiet", "--no-checkout", "--single-branch", "--branch", branch, repo_path, checkout_path]

      # A clone takes the clone's local default branch, so origin's is copied in before the checkout.
      with :ok <- with_clone_lock(repo_path, fn -> git(repo_path, args) end),
           :ok <- Git.copy_default_branch(project, checkout_path),
           :ok <- git(checkout_path, ["checkout", "--quiet", "--detach", "origin/#{branch}"]) do
        {:ok, checkout_path}
      else
        {:error, output} ->
          File.rm_rf!(checkout_path)
          {:error, "Failed to create the checkout at #{checkout_path}: #{output}"}
      end
    end
  end

  defp git(path, args) do
    case Tools.run("git", args, cd: path, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, _code} -> {:error, String.trim(output)}
    end
  end
end
