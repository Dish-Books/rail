defmodule Rail.Pipeline.Utils.PlatformCi do
  @moduledoc false

  import Rail.Pipeline.Utils.CiPlatforms
  import Rail.Pipeline.Utils.PathPlatforms

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @live [:waiting_for_resources, :waiting_for_usage, :starting, :running]

  @doc """
  Where CI stands on `commit` for each of `task`'s platforms that runs it: `%{platform, os_process, state}`, the
  platform's latest CI run and `:running`, `:passed`, `:failed` or `:pending`. A platform whose last run passed on an
  earlier commit counts as passed on `commit` when nothing since touched its paths, so a fix re-runs only the
  platforms it can have broken. `settled` are CI runs as they just exited, which stand in for their rows, and their
  platforms count whatever the project says now.
  """
  def platform_ci(%Task{} = task, commit, settled \\ []) do
    latest = settled ++ Tools.list_os_processes(task_id: task.id, kind: :ci)
    project = Repo.get!(Project, task.project_id)
    platforms = Enum.uniq(Enum.map(ci_platforms(task), & &1.platform) ++ Enum.map(settled, & &1.platform))

    for platform <- platforms do
      os_process = Enum.find(latest, &(&1.platform == platform))
      %{platform: platform, os_process: os_process, state: state(os_process, task, project, commit)}
    end
  end

  defp state(nil, _task, _project, _commit), do: :pending
  defp state(%OsProcess{status: status}, _task, _project, _commit) when status in @live, do: :running
  defp state(%OsProcess{exit_code: 0, head_sha: commit}, _task, _project, commit), do: :passed

  defp state(%OsProcess{exit_code: 0, head_sha: "" <> earlier, platform: platform}, task, project, "" <> commit) do
    case Git.list_diff_paths(task, earlier, commit) do
      {:ok, paths} -> if platform in path_platforms(project, paths), do: :pending, else: :passed
      {:error, :unreadable} -> :pending
    end
  end

  defp state(%OsProcess{exit_code: 0}, _task, _project, _commit), do: :pending
  defp state(%OsProcess{}, _task, _project, _commit), do: :failed
end
