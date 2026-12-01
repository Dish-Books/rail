defmodule Rail.Git.Actions.CopyDefaultBranch do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @doc """
  Brings `task`'s repository up to the default branch the project's clone last fetched, as `origin`'s: the task's
  pod fetches it from there. Returns `:ok` or `{:error, output}`.
  """
  def copy_default_branch(%Project{clone_path: clone_path, default_branch: branch}, %Task{} = task) do
    ref = "refs/remotes/origin/#{branch}"
    fetch = ["fetch", "--quiet", "--no-write-fetch-head", clone_path, "+#{ref}:#{ref}"]

    case Tools.run("git", fetch, cd: Task.repo_path(task), stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, _code} -> {:error, String.trim(output)}
    end
  end
end
