defmodule Rail.Pipeline.Utils.StartCi do
  @moduledoc """
  Runs each platform's CI command against the commit the engineer's worktree is on, in that platform's sandbox, all at
  once. A platform whose CI passed on an earlier commit that nothing since touched for it is carried forward rather
  than run again, unless a person asked for every platform.

  It gets the ticket owner's git identity, since recording its result may mean a
  commit, as a receipt is, and no credential: Rail pushes what CI leaves, once it
  has seen it pass.
  """

  import Rail.Pipeline.Utils.BroadcastPipelineChanged
  import Rail.Pipeline.Utils.CiPlatforms
  import Rail.Pipeline.Utils.PlatformCi
  import Rail.Pipeline.Utils.PlatformCommand
  import Rail.Pipeline.Utils.PlatformName

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools

  @doc """
  Starts CI on `run`, every platform with `all: true`. Returns `{:ok, os_process}`, the first CI started, or
  `{:error, run}` with the run failed on why it could not start.
  """
  def start_ci(%Run{task: %Task{} = task} = run, opts \\ []) do
    %Project{} = project = Repo.get!(Project, task.project_id)
    {:ok, running} = run |> Run.changeset(%{status: :running, error: nil, exit_code: nil}) |> Repo.update()
    broadcast_pipeline_changed(running)
    head = Git.branch_fingerprint(task)[:head_sha]
    passed = for %{state: :passed, platform: platform} <- platform_ci(task, head), do: platform

    {to_run, carried} =
      Enum.split_with(ci_platforms(task), &(Keyword.get(opts, :all, false) or &1.platform not in passed))

    if carried != [] do
      Pipeline.append_run_events(running.id, nil, [
        "[rail] CI on #{names(carried)} passed on an earlier commit that this one changes nothing of theirs since, " <>
          "so only #{names(to_run)} runs."
      ])
    end

    with {:ok, env} <- Git.ci_env(project, task),
         {:ok, [first | _rest]} <- start_each(running, task, to_run, env, head) do
      {:ok, first}
    else
      {:error, reason} ->
        attrs = %{status: :finished, error: "Could not start CI: #{inspect(reason)}"}
        {:ok, failed} = running |> Run.changeset(attrs) |> Repo.update()
        {:error, broadcast_pipeline_changed(failed)}
    end
  end

  defp start_each(%Run{} = running, %Task{} = task, platforms, env, head) do
    platforms
    |> Enum.reduce_while({:ok, []}, fn settings, {:ok, started} ->
      opts = [
        env: env,
        platform: settings.platform,
        timeout_ms: to_timeout(minute: settings.ci_timeout_minutes),
        head_sha: head,
        reserved_cpus: settings.reserved_cpus,
        reserved_memory_gb: settings.reserved_memory_gb
      ]

      case Tools.start_command_process(running, :ci, platform_command(task, settings, settings.ci_command), opts) do
        {:ok, os_process} -> {:cont, {:ok, [os_process | started]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> then(fn
      {:ok, started} -> {:ok, Enum.reverse(started)}
      {:error, reason} -> {:error, reason}
    end)
  end

  defp names(settings), do: Enum.map_join(settings, " and ", &platform_name(&1.platform))
end
