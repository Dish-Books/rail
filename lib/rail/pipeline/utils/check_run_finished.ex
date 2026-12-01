defmodule Rail.Pipeline.Utils.CheckRunFinished do
  @moduledoc """
  Where a finished checking run leaves its round. QA, one run per platform the task spans, and the code reviewer
  owe a report each. All started together, so the last of them to finish starts the review agent, which does not
  wait on the demo.

  The run is latched done here, under the task's lock, so of two that finish together one sees the other done.
  """

  import Ecto.Query
  import Rail.Pipeline.Utils.StartRoleRun

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Roles.Schemas.Role

  @checks [:qa, :review]

  @doc "Finishes `run` as QA's or the code reviewer's."
  def check_run_finished(%Run{role: %Role{stage: stage}, task: %Task{} = task} = run, _opts) when stage in @checks do
    if Keyword.has_key?(Pipeline.read_reports(task), report(stage, run.platform)) do
      {:ok, {done, last?}} =
        Repo.transaction(fn ->
          Repo.one!(from t in Task, where: t.id == ^task.id, select: t.id, lock: "FOR UPDATE")
          {:ok, done} = run |> Run.changeset(%{stage_outcome: :done}) |> Repo.update()
          {done, waiting(task) == []}
        end)

      # Outside the transaction, since a spawn reads its run from another process.
      with true <- last?, {:ok, %Role{} = role} <- Roles.get_role(project_id: task.project_id, stage: :review_lead) do
        {:ok, %Run{}} = start_role_run(task, role, fresh: true)
      end

      %{done | task: run.task, role: run.role}
    else
      fail(run, "#{name(stage)} did not save its report.")
    end
  end

  defp report(:qa, :ios), do: :qa_ios
  defp report(:qa, :android), do: :qa_android
  defp report(stage, _platform), do: stage

  # QA is done once each platform the task spans that QA started on has had its say.
  defp waiting(%Task{} = task) do
    stages = Repo.all(from role in Role, where: role.project_id == ^task.project_id, select: role.stage)
    task = Repo.get!(Task, task.id)

    runs =
      Repo.all(
        from r in Run,
          join: role in assoc(r, :role),
          where: r.task_id == ^task.id and role.stage in @checks,
          select: {{role.stage, r.platform}, r.stage_outcome}
      )

    owed = [{:review, nil} | for(platform <- Task.ordered_platforms(task), do: {:qa, if(platform != :web, do: platform)})]
    done? = fn check -> Enum.any?(runs, &match?({^check, outcome} when outcome in [:done, :skipped], &1)) end
    started? = fn {stage, _platform} = check -> stage == :review or List.keymember?(runs, check, 0) end

    # A role the project does not have checks nothing, so nothing waits on it.
    Enum.reject(owed, fn {stage, _platform} = check -> done?.(check) or not started?.(check) or stage not in stages end)
  end

  defp name(:qa), do: "QA"
  defp name(:review), do: "The code reviewer"

  defp fail(%Run{} = run, error) do
    {:ok, failed} = run |> Run.changeset(%{error: error}) |> Repo.update()
    %{failed | task: run.task, role: run.role}
  end
end
