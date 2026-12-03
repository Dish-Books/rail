defmodule Rail.Git.Actions.ReadBranchFile do
  @moduledoc false

  import Rail.Git.Utils.TaskBranch

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools

  @doc """
  Reads `path` as it stands on `task`'s branch in its repository: what the sandbox last synced, or the default branch
  it started from. Returns `{:ok, text}`, `{:error, :missing}` when the branch has no such file, or
  `{:error, output}`.
  """
  def read_branch_file(%Task{} = task, path) when is_binary(path) do
    repo = Task.repo_path(task)
    ref = "refs/heads/#{task_branch(task)}"

    case Tools.run("git", ["cat-file", "-e", "#{ref}:#{path}"], cd: repo, stderr_to_stdout: true) do
      {_exists, 0} ->
        case Tools.run("git", ["show", "#{ref}:#{path}"], cd: repo, stderr_to_stdout: true) do
          {text, 0} -> {:ok, text}
          # coveralls-ignore-next-line (a blob git just said exists could not be shown)
          {output, _code} -> {:error, String.trim(output)}
        end

      {_missing, _code} ->
        {:error, :missing}
    end
  end
end
