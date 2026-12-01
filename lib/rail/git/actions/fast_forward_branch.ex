defmodule Rail.Git.Actions.FastForwardBranch do
  @moduledoc """
  Moves a task's branch up to the default branch its project's clone last fetched, when the branch has nothing of its
  own on top of where it forked: a fast-forward, which cannot conflict. Uncommitted work comes along, merged as git
  would merge it, and stays uncommitted.

  A live checkout moves where it is, in its sandbox or on Rail's disk, and then syncs, so no later sync puts the old
  branch back. With no sandbox running, the repository moves and its snapshot of the work with it; the sandbox's
  checkout follows on its next connection, as `checkout` brings a branch that is behind up to Rail's.
  """

  import Rail.Git.Utils.LocalCheckout
  import Rail.Git.Utils.SnapshotWork
  import Rail.Git.Utils.TaskBranch
  import Rail.Git.Utils.WipCommit

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @wip "refs/rail/wip"

  @doc """
  Fast-forwards `task`'s branch to `origin/<default branch>`. Returns `{:ok, :up_to_date}`, `{:ok, %{from: sha, to:
  sha}}` once moved, or `{:error, reason}` with nothing moved: `:own_commits` when the branch has commits the default
  branch lacks, `{:conflicts, paths}` when its uncommitted work conflicts with what the default branch changed, or
  what git or the sandbox said.
  """
  def fast_forward_branch(%Project{default_branch: base} = project, %Task{} = task) do
    repo = Task.repo_path(task)

    with :ok <- Git.sync_checkout(task, fresh: true),
         # One that fails leaves the copy fetched last, which is still the default branch as Rail last had it.
         _copied = Git.copy_default_branch(project, task),
         {:ok, head} <- git(repo, ["rev-parse", "--verify", "refs/heads/#{task_branch(task)}^{commit}"]),
         {:ok, target} <- git(repo, ["rev-parse", "--verify", "refs/remotes/origin/#{base}^{commit}"]) do
      cond do
        ancestor?(repo, target, head) ->
          {:ok, :up_to_date}

        not ancestor?(repo, head, target) ->
          {:error, :own_commits}

        true ->
          with :ok <- move(Rail.sandbox_runtime(), project, task, head, target), do: {:ok, %{from: head, to: target}}
      end
    end
  end

  defp move(:local, %Project{}, %Task{} = task, head, target) do
    case local_checkout(task) do
      checkout when is_binary(checkout) ->
        with :ok <- advance(checkout, head, target), do: Git.sync_checkout(task, fresh: true)

      nil ->
        move_repo(task, head, target)
    end
  end

  defp move(:docker, %Project{} = project, %Task{} = task, head, target) do
    with {:ok, params} <- Git.checkout_params(project, task) do
      case Tools.call_sandbox(task, "checkout", %{params | "head" => target}) do
        {:ok, %{"kept" => "diverged"}} -> {:error, :own_commits}
        {:ok, %{"kept" => "conflicts", "paths" => paths}} -> {:error, {:conflicts, paths}}
        {:ok, %{"head" => ^target}} -> Git.sync_checkout(task, fresh: true)
        # A runner from before `head` was read, or a checkout that moved on meanwhile.
        {:ok, %{} = stayed} -> {:error, "the sandbox's checkout stayed at #{stayed["head"] || "its commit"}"}
        {:error, :not_running} -> move_repo(task, head, target)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # The same steps as the runner's advance: the work merged onto the new head, then the branch moved under it.
  defp advance(checkout, head, target) do
    with {:ok, ^head} <- git(checkout, ["rev-parse", "HEAD"]),
         {:ok, work} <- snapshot_work(checkout),
         {:ok, tree} <- merge_work(checkout, head, target, work),
         {:ok, _read} <- git(checkout, ["read-tree", "-u", "--reset", tree]),
         {:ok, _moved} <- git(checkout, ["update-ref", "-m", "rail: up to the default branch", "HEAD", target, head]),
         {:ok, _reset} <- git(checkout, ["reset", "--quiet"]) do
      :ok
    else
      {:ok, moved} -> {:error, "the checkout moved to #{moved} meanwhile"}
      {:error, reason} -> {:error, reason}
    end
  end

  # The snapshot is the checkout's work only while it sits on the branch's head; one from an earlier head is left be.
  # The branch moves first, on the condition it is still at `head`, so a move that loses a race takes no work with it.
  defp move_repo(%Task{} = task, head, target) do
    repo = Task.repo_path(task)

    carried =
      case git(repo, ["rev-parse", @wip, "#{@wip}^"]) do
        {:ok, shas} -> carry(repo, String.split(shas), head, target)
        {:error, _no_snapshot} -> {:ok, nil}
      end

    with {:ok, moved} <- carried,
         {:ok, _branch} <- git(repo, ["update-ref", "refs/heads/#{task_branch(task)}", target, head]) do
      case moved do
        {wip, carried_wip} -> with {:ok, _wip} <- git(repo, ["update-ref", @wip, carried_wip, wip]), do: :ok
        nil -> :ok
      end
    end
  end

  defp carry(repo, [wip, head], head, target) do
    with {:ok, tree} <- merge_work(repo, head, target, wip),
         {:ok, carried} <- wip_commit(repo, tree, target),
         do: {:ok, {wip, carried}}
  end

  defp carry(_repo, _earlier_snapshot, _head, _target), do: {:ok, nil}

  # Merges `work`, a commit on `head`, onto `target`, as git would merge the two. Returns the merged tree.
  defp merge_work(path, head, target, work) do
    case Tools.run(
           "git",
           ["merge-tree", "--write-tree", "--name-only", "--no-messages", "--merge-base=#{head}", target, work],
           cd: path,
           stderr_to_stdout: true
         ) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, 1} -> {:error, {:conflicts, output |> String.split("\n", trim: true) |> Enum.drop(1) |> Enum.uniq()}}
      {output, _code} -> {:error, String.trim(output)}
    end
  end

  defp ancestor?(repo, ancestor, commit),
    do: match?({_output, 0}, Tools.run("git", ["merge-base", "--is-ancestor", ancestor, commit], cd: repo))

  defp git(path, args) do
    case Tools.run("git", args, cd: path, stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, _code} -> {:error, String.trim(output)}
    end
  end
end
