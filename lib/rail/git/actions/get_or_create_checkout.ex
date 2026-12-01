defmodule Rail.Git.Actions.GetOrCreateCheckout do
  @moduledoc false

  import Rail.Git.Utils.TaskBranch
  import Rail.Git.Utils.WithCloneLock

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @doc """
  Gets the task's repository or makes it. The checkout itself is its sandbox's, which clones it from this repository
  over its socket (`Rail.Git.checkout_params/2`).

  The repository is bare and Rail's: its config is Rail's own, its objects are borrowed from the project's clone, and
  it holds the branch, the remote branches Rail fetched, and what the checkout last synced into it. A task with a pull
  request continues its branch as `origin` has it; any other starts a new one from `origin/<default branch>`, fetched
  first.
  """
  def get_or_create_checkout(%Project{} = project, %Task{checkout_path: path} = task) when is_binary(path) do
    repo = Task.repo_path(task)

    # Two starts at once build in one place, so the second waits and then finds the first's repository.
    made = with_clone_lock(repo, fn -> make_repo(project, task, repo) end)

    case made do
      :ok -> {:ok, path}
      {:error, reason} when is_binary(reason) -> {:error, "Failed to create the task's clone at #{path}: #{reason}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp make_repo(%Project{} = project, %Task{} = task, repo) do
    if File.dir?(repo) do
      :ok
    else
      # Made beside its path and moved in last, so a failure or a restart midway leaves nothing to reuse.
      building = repo <> ".new"
      File.rm_rf!(building)
      File.mkdir_p!(Path.dirname(repo))

      with :ok <- Git.fetch_default_branch(project, :clone),
           :ok <- init(project, building),
           :ok <- branch(project, task, building),
           :ok <- ok(git(building, ["symbolic-ref", "HEAD", "refs/heads/#{task_branch(task)}"])),
           :ok <- rename(building, repo) do
        :ok
      else
        {:error, reason} ->
          File.rm_rf!(building)
          {:error, reason}
      end
    end
  end

  # No template, so no sample hooks, and the clone's objects borrowed rather than copied.
  defp init(%Project{clone_path: clone, default_branch: default}, building) do
    ref = "refs/remotes/origin/#{default}"

    with {:ok, format} <- git(clone, ["rev-parse", "--show-object-format"]),
         {:ok, origin} <- git(clone, ["remote", "get-url", "origin"]),
         {:ok, objects} <- git(clone, ["rev-parse", "--path-format=absolute", "--git-path", "objects"]),
         {:ok, _made} <-
           git(Path.dirname(building), ["init", "--quiet", "--bare", "--template=", "--object-format=#{format}", building]) do
      File.mkdir_p!(Path.join(building, "objects/info"))
      File.write!(Path.join(building, "objects/info/alternates"), objects <> "\n")

      # A bare repository keeps no reflog unless told to, and check_push/1 reads the branch's.
      settings = [
        {"core.logallrefupdates", "true"},
        {"remote.origin.url", origin},
        {"remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"}
      ]

      with :ok <- Enum.reduce_while(settings, :ok, &config(building, &1, &2)),
           do: ok(git(building, ["fetch", "--quiet", "--no-tags", "--no-write-fetch-head", clone, "+#{ref}:#{ref}"]))
    end
  end

  defp config(building, {key, value}, :ok) do
    case git(building, ["config", key, value]) do
      {:ok, _set} -> {:cont, :ok}
      {:error, output} -> {:halt, {:error, output}}
    end
  end

  defp branch(%Project{} = project, %Task{} = task, building) do
    branch = task_branch(task)

    if is_integer(task.pr_number),
      do: Git.fetch_branch(project, building, branch),
      else: new_branch(project, building, branch)
  end

  # No upstream, so the branch reads as never pushed rather than as tracking the base.
  defp new_branch(%Project{default_branch: default}, building, branch),
    do: ok(git(building, ["branch", "--no-track", branch, "origin/#{default}"]))

  defp rename(from, to) do
    case File.rename(from, to) do
      :ok -> :ok
      {:error, reason} -> {:error, "#{to}: #{:file.format_error(reason)}"}
    end
  end

  defp ok({:ok, _output}), do: :ok
  defp ok({:error, output}), do: {:error, output}

  defp git(path, args) do
    case Tools.run("git", args, cd: path, stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, _code} -> {:error, String.trim(output)}
    end
  end
end
