defmodule Rail.Git.Actions.GetOrCreateCheckout do
  @moduledoc false

  import Ecto.Query
  import Rail.Git.Utils.TaskBranch
  import Rail.Git.Utils.WithCloneLock

  alias Rail.Git
  alias Rail.Git.Schemas.BranchPush
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools

  @doc """
  Gets the task's repository or makes it. The checkout itself is its sandbox's, which clones it from this repository
  over its socket (`Rail.Git.checkout_params/2`).

  The repository is bare and Rail's: its config is Rail's own, its objects are borrowed from the project's clone, and
  it holds the branch, the remote branches Rail fetched, and what the checkout last synced into it. It is a cache: one
  Rail's disk lost is made again the same way. A task with a pull request, or whose branch Rail has pushed, continues
  its branch as `origin` has it; any other starts a new one from `origin/<default branch>`, fetched first.
  """
  def get_or_create_checkout(%Project{} = project, %Task{checkout_path: path} = task) when is_binary(path) do
    repo = Task.repo_path(task)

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

  defp init(%Project{default_branch: default} = project, building) do
    clone = Project.clone_path(project)
    ref = "refs/remotes/origin/#{default}"

    with {:ok, format} <- git(clone, ["rev-parse", "--show-object-format"]),
         {:ok, origin} <- git(clone, ["remote", "get-url", "origin"]),
         {:ok, objects} <- git(clone, ["rev-parse", "--path-format=absolute", "--git-path", "objects"]),
         {:ok, _made} <-
           git(Path.dirname(building), ["init", "--quiet", "--bare", "--template=", "--object-format=#{format}", building]) do
      File.mkdir_p!(Path.join(building, "objects/info"))
      File.write!(Path.join(building, "objects/info/alternates"), objects <> "\n")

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

    if is_integer(task.pr_number) or pushed?(task, branch),
      do: Git.fetch_branch(project, building, branch),
      else: new_branch(project, building, branch)
  end

  defp pushed?(%Task{id: task_id}, branch) when is_binary(task_id),
    do: Repo.exists?(from p in BranchPush, where: p.task_id == ^task_id and p.branch == ^branch)

  defp pushed?(%Task{id: nil}, _branch), do: false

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
