defmodule Rail.Pipeline.Utils.StartRoleRun do
  @moduledoc """
  Starts a role's run on a task: the run is marked running, the checkout made ready, and the role's agent spawned
  on its own brief. Rail starts every agent this way, one run a role, and none leads another: the one subagent is
  the check Plan and the review agent have read each plan they save.
  """

  import Rail.Pipeline.Utils.BroadcastPipelineChanged
  import Rail.Pipeline.Utils.PrepareCheckout
  import Rail.Pipeline.Utils.RefreshTaskPlatforms
  import Rail.Pipeline.Utils.StartSetup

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
    {task, checkout_path} = checkout(task)
    task = if role.stage == :engineer and checkout_path, do: place_engineer(task), else: task
    {:ok, %Run{} = run} = Pipeline.start_or_resume_run(task, role, checkout_path, opts)

    {:ok, settled} =
      if checkout_path do
        case start_setup(run) do
          :not_needed -> start_agent(%{run | role: role}, opts)
          {:ok, os_process} -> {:ok, os_process.run}
          {:error, %Run{} = failed} -> {:ok, failed}
        end
      else
        {:ok, fail(run, "Could not prepare the checkout at #{task.checkout_path}.")}
      end

    {:ok, broadcast_pipeline_changed(settled)}
  end

  defp place_engineer(%Task{} = task) do
    case refresh_task_platforms(task) do
      %Task{sandbox_platform: nil, platforms: platforms} = task ->
        attrs =
          case Task.hardest_platform(platforms) do
            :web -> %{sandbox_platform: :web}
            hardest -> %{sandbox_platform: hardest, setup_finished_at: nil}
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

  defp checkout(%Task{} = task) do
    with %Project{} = project <- Repo.get(Project, task.project_id),
         {:ok, task, resolved} <- prepare_checkout(project, task) do
      {task, resolved}
    else
      _unavailable -> {task, nil}
    end
  end

  defp fail(%Run{} = run, error) do
    {:ok, run} = run |> Run.changeset(%{error: error, status: :failed}) |> Repo.update()
    run
  end

  defp start_process(%Run{role: %Role{stage: :curator}} = run, opts), do: Pipeline.start_curator_run(run, opts)
  defp start_process(%Run{} = run, _opts), do: start_process(run)

  defp start_process(%Run{role: %Role{stage: :plan}} = run), do: Pipeline.start_plan_run(run)
  defp start_process(%Run{role: %Role{stage: :engineer}} = run), do: Pipeline.start_engineer_run(run)
  defp start_process(%Run{role: %Role{stage: :review_lead}} = run), do: Pipeline.start_review_run(run)

  defp start_process(%Run{role: %Role{stage: stage}} = run) when stage in [:qa, :review, :demo],
    do: Pipeline.start_check_run(run)

  defp start_process(%Run{role: %Role{custom_stage: name}} = run) when is_binary(name),
    do: Pipeline.start_custom_stage_run(run)
end
