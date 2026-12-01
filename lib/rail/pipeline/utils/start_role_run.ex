defmodule Rail.Pipeline.Utils.StartRoleRun do
  @moduledoc """
  Starts a role's run on a task: the run is marked running, the worktree made ready, and the role's agent spawned
  on its own brief. Rail starts every agent this way, one run a role, and none leads another: the one subagent is
  the check Plan and the review agent have read each plan they save.
  """

  import Rail.Pipeline.Utils.BroadcastPipelineChanged
  import Rail.Pipeline.Utils.PrepareWorktree
  import Rail.Pipeline.Utils.RefreshTaskPlatforms
  import Rail.Pipeline.Utils.StartWorktreeSetup

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role

  @doc """
  Starts `role`'s run on `task` and returns `{:ok, run}`, running or failed. `fresh: true` starts a new conversation,
  as each round does, and `new_pass: true` tells the curator its task was marked ready again.
  """
  def start_role_run(%Task{} = task, %Role{} = role, opts \\ []) do
    # The run is started before the spawn is attempted, since starting it is what unlatches it, and every way
    # out settles it: a run left running with no process behind it is one nothing recovers.
    {task, worktree_path} = worktree(task)
    task = if role.stage == :engineer and worktree_path, do: place_engineer(task), else: task
    {:ok, %Run{} = run} = Pipeline.start_or_resume_run(task, role, worktree_path, opts)

    {:ok, settled} =
      if worktree_path do
        case start_worktree_setup(run) do
          # The run's own role is the stored row; this one carries the prompt the repo merged.
          :not_needed -> start_agent(%{run | role: role}, opts)
          {:ok, os_process} -> {:ok, os_process.run}
          {:error, %Run{} = failed} -> {:ok, failed}
        end
      else
        {:ok, fail(run, "Could not prepare the worktree at #{task.worktree_path}.")}
      end

    {:ok, broadcast_pipeline_changed(settled)}
  end

  # The engineer works in its task's hardest platform's sandbox, chosen at its first turn and kept: one placed on the Mac
  # is a new sandbox, which the worktree's setup has not run in yet.
  defp place_engineer(%Task{} = task) do
    case refresh_task_platforms(task) do
      %Task{sandbox_platform: nil, platforms: platforms} = task ->
        attrs =
          case Task.hardest_platform(platforms) do
            :web -> %{sandbox_platform: :web}
            hardest -> %{sandbox_platform: hardest, worktree_setup_at: nil}
          end

        {:ok, placed} = task |> Task.changeset(attrs) |> Repo.update()
        placed

      %Task{} = placed ->
        placed
    end
  end

  defp start_agent(%Run{} = run, opts) do
    case start_process(run, opts) do
      {:ok, os_process} -> {:ok, os_process.run}
      {:error, {:spawn_failed, _reason, %Run{} = failed}} -> {:ok, failed}
      {:error, :dispatch_disabled} -> {:ok, fail(run, "Dispatch is off, so no agent was started for this stage.")}
    end
  end

  defp worktree(%Task{} = task) do
    with %Project{} = project <- Repo.get(Project, task.project_id),
         {:ok, task, resolved} <- prepare_worktree(project, task) do
      {task, resolved}
    else
      _unavailable -> {task, nil}
    end
  end

  defp fail(%Run{} = run, error) do
    {:ok, run} = run |> Run.changeset(%{error: error, status: :failed}) |> Repo.update()
    run
  end

  # Only the curator's brief depends on why it starts.
  defp start_process(%Run{role: %Role{stage: :curator}} = run, opts), do: Pipeline.start_curator_run(run, opts)
  defp start_process(%Run{} = run, _opts), do: start_process(run)

  # Each stage spawns itself on a brief of its own.
  # The run carries its task and its role, so it is the whole of what a spawn needs.
  defp start_process(%Run{role: %Role{stage: :plan}} = run), do: Pipeline.start_plan_run(run)
  defp start_process(%Run{role: %Role{stage: :engineer}} = run), do: Pipeline.start_engineer_run(run)
  defp start_process(%Run{role: %Role{stage: :review_lead}} = run), do: Pipeline.start_review_run(run)

  defp start_process(%Run{role: %Role{stage: stage}} = run) when stage in [:qa, :review, :demo],
    do: Pipeline.start_check_run(run)

  defp start_process(%Run{role: %Role{custom_stage: name}} = run) when is_binary(name),
    do: Pipeline.start_custom_stage_run(run)
end
