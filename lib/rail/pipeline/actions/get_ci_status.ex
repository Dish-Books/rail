defmodule Rail.Pipeline.Actions.GetCiStatus do
  @moduledoc false

  import Rail.Pipeline.Utils.CiPlatforms
  import Rail.Pipeline.Utils.PassingCi
  import Rail.Pipeline.Utils.PlatformCi

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools

  @doc """
  Where CI stands for `run`, the engineer's or the Review lead's: `nil` for a project without CI or a run whose task
  is gone, or its `state`, the latest CI `os_process`, if any, its `failures` in a row, and `platforms`, each of the
  task's platforms that runs CI with its own `state` and latest `os_process`.

  `:pending` is a commit CI has not passed yet, including one that moved on from
  an earlier pass. `:running` includes CI still in line for its CPUs.
  """
  def get_ci_status(%Run{} = run), do: run |> Repo.preload(:task) |> ci_status()

  # A run whose task was just deleted, by Discard or with its issue, has no CI to show.
  defp ci_status(%Run{task: %Task{} = task} = run) do
    if ci_platforms(task) == [] do
      nil
    else
      platforms = platform_ci(task, Git.branch_fingerprint(task)[:head_sha])

      %{
        state: state(platforms, task),
        os_process: List.first(Tools.list_os_processes(run_id: run.id, kind: :ci)),
        failures: run.ci_failure_streak,
        platforms: platforms
      }
    end
  end

  defp ci_status(%Run{}), do: nil

  defp state(platforms, %Task{} = task) do
    states = Enum.map(platforms, & &1.state)

    cond do
      :running in states -> :running
      :failed in states -> :failed
      passing_ci(task) -> :passed
      true -> :pending
    end
  end
end
