defmodule Rail.Git.Actions.CheckPush do
  @moduledoc """
  Says whether a task's branch extends what its remote branch holds, which a push that is never forced
  needs, and why not when it does not: the branch rewrote commits Rail pushed, which the agents may not
  do, or someone pushed to it outside Rail. Either way, merging `origin/<branch>` in is the way on.
  """

  import Ecto.Query
  import Rail.Git.Utils.WithCloneLock
  import Rail.Git.Utils.WorkTree

  alias Rail.Git
  alias Rail.Git.Schemas.BranchPush
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools

  @doc """
  Fetches `task`'s branch from `origin` and checks the branch against it. Returns `:ok` when the branch holds all of
  it, or the remote has no such branch or cannot be read, so the push says what is wrong;
  `{:error, :history_rewritten}` when everything the remote holds came from commits Rail pushed as the branch; and
  `{:error, :pushed_outside_rail}` when it holds one Rail never pushed.
  """
  def check_push(%Task{branch_name: branch} = task) do
    project = Repo.get!(Project, task.project_id)

    with {:ok, _checkout} <- Git.get_or_create_checkout(project, task),
         {:ok, clone} <- Git.ensure_clone(project),
         {:ok, env} <- Git.credential_env(project),
         {_fetched, 0} <- fetch(clone, task, branch, env),
         %{repo: repo, branch: ref} <- work_tree(task),
         {_output, 1} <- git(repo, ["merge-base", "--is-ancestor", "origin/#{branch}", ref]) do
      if held?(task, repo, branch), do: {:error, :history_rewritten}, else: {:error, :pushed_outside_rail}
    else
      _pushable_or_unknown -> :ok
    end
  end

  defp fetch(clone, %Task{} = task, branch, env) do
    ref = "refs/remotes/origin/#{branch}"
    copy = ["fetch", "--quiet", "--no-tags", "--no-write-fetch-head", clone, "+#{ref}:#{ref}"]

    with_clone_lock(clone, fn ->
      with {_fetched, 0} <-
             Tools.run("git", ["fetch", "--quiet", "origin", "+refs/heads/#{branch}:#{ref}"],
               cd: clone,
               env: env,
               stderr_to_stdout: true
             ),
           do: git(Task.repo_path(task), copy)
    end)
  end

  defp held?(%Task{id: task_id}, repo, branch) do
    tips = Repo.all(from p in BranchPush, where: p.task_id == ^task_id and p.branch == ^branch, select: p.sha)

    match?(
      {"", 0},
      git(repo, ["rev-list", "--ignore-missing", "-n", "1", "origin/#{branch}", "--not" | Enum.uniq(tips)])
    )
  end

  defp git(path, args), do: Tools.run("git", args, cd: path, stderr_to_stdout: true)
end
