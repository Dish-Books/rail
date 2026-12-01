defmodule Rail.Git.Actions.ListDiffPaths do
  @moduledoc false

  import Rail.Git.Utils.WorkTree

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools

  @doc """
  The files that differ between `from` and `to` on `task`'s branch, sorted, as `{:ok, paths}`, or `{:error,
  :unreadable}` when git cannot say. `from` is a commit, or `:base` for where the branch left its default branch; `to`
  is a commit, or nil for the branch's head.
  """
  def list_diff_paths(%Task{} = task, from, to \\ nil) do
    with %{repo: repo, head: head} <- work_tree(task),
         {output, 0} <- Tools.run("git", ["diff", "--name-only", "-z", range(task, from, to || head)], cd: repo) do
      {:ok, Enum.sort(String.split(output, <<0>>, trim: true))}
    else
      _unreadable -> {:error, :unreadable}
    end
  end

  defp range(%Task{} = task, :base, to) do
    %Project{default_branch: default_branch} = Repo.get!(Project, task.project_id)
    "origin/#{default_branch}...#{to}"
  end

  defp range(%Task{}, from, to) when is_binary(from), do: "#{from}..#{to}"
end
