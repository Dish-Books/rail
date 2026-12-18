defmodule Rail.Pipeline.Actions.ApproveFixPlan do
  @moduledoc """
  Approves the plan the review agent saved for the next round, the only thing that starts its changes: the plan
  becomes the task's next round, approved, and the task goes back to Engineer, where a `StartEngineer` job
  committed with the move starts the engineer on it with a clean conversation. Only the version the person read,
  still waiting, is approved, once `check_fix_plan_start/3` finds nothing left behind, and the other readers' comments
  left unsent on it go. Anyone who can open the project approves a later round's plan. A plan that changes the
  ticket, as a person asked, puts the new ticket on its round and on the issue. The branch is checked against the
  default branch once more as it is approved, and a branch that would conflict with it has the round merge it first,
  whatever the plan says.
  """

  import Ecto.Query
  import Rail.Pipeline.Utils.BroadcastPipelineChanged
  import Rail.Pipeline.Utils.BroadcastPlanComments
  import Rail.Pipeline.Utils.MergeBaseSection
  import Rail.Pipeline.Utils.PublishDesign
  import Rail.Pipeline.Utils.WriteDocumentVersion
  import Rail.Pipeline.Utils.WriteFixPlan

  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Workers.StartEngineer
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Scope

  @doc """
  Approves version `version` of the fix plan on `run`, the task's review run, as the scope's user, and queues the
  engineer's start. Returns `{:ok, run}`, or `{:error, reason}`: `{:fix_plan_replaced, saved_at}` when a later
  version was saved, `{:fix_plan_not_waiting, state}` when it is not waiting on approval, `:stage_running` while
  anything works on the task, or what `check_fix_plan_start/3` refuses.
  """
  def approve_fix_plan(%Scope{} = scope, %Run{} = run, version) when is_integer(version) do
    result =
      Repo.transaction(fn ->
        task = Repo.one!(from t in Task, where: t.id == ^run.task_id, lock: "FOR UPDATE")
        task = Repo.preload(task, [:issue, :project, runs: :role])
        findings = Pipeline.list_findings(task)

        with true <- Scope.can_access_project?(scope, task.project_id) || {:error, :not_found},
             false <- Task.running?(task) && {:error, :stage_running},
             %FixPlan{} = fix_plan <- Pipeline.read_fix_plan(task) || {:error, :no_fix_plan},
             :ok <- latest(fix_plan, version),
             :waiting <- waiting(FixPlan.state(fix_plan, task, findings)),
             :ok <- Pipeline.check_fix_plan_start(scope, task, findings) do
          {approve(scope, task, fix_plan), drop_unsent_comments(task)}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, {%Task{} = task, authors}} <- result do
      broadcast_pipeline_changed(task)
      Enum.each(authors, &broadcast_plan_comments(task.id, &1))
      {:ok, Repo.get!(Run, run.id)}
    end
  end

  defp drop_unsent_comments(%Task{id: task_id}) do
    {_count, authors} =
      Repo.delete_all(
        from(comment in PlanComment,
          where: comment.task_id == ^task_id and comment.target == :fix_plan and comment.status == :unsent,
          select: comment.user_id
        )
      )

    Enum.uniq(authors)
  end

  defp latest(%FixPlan{version: version}, version), do: :ok
  defp latest(%FixPlan{saved_at: saved_at}, _read), do: {:error, {:fix_plan_replaced, saved_at}}

  defp waiting(:waiting), do: :waiting
  defp waiting(state), do: {:error, {:fix_plan_not_waiting, state}}

  defp approve(%Scope{user: user}, %Task{} = task, %FixPlan{} = fix_plan) do
    {:ok, task} = Pipeline.check_base(task)
    fix_plan = %{fix_plan | base_conflicts: task.base_conflicts}
    %Project{default_branch: base} = task.project
    {:ok, round} = Pipeline.create_round(task)

    {:ok, approved} =
      round
      |> Round.approve_changeset(user && user.id)
      |> Ecto.Changeset.change(
        plan: add_merge_base_section(fix_plan.plan, base, fix_plan.base_conflicts),
        plan_version: fix_plan.version,
        plan_saved_at: fix_plan.saved_at,
        record_demo: fix_plan.record_demo,
        base_head: fix_plan.head
      )
      |> amend(fix_plan)
      |> Repo.update()

    ticket = ticket_fields(approved.ticket)
    :ok = write_document_version(task, ticket_fields(round.ticket), ticket, %{target: :ticket, fields: ticket})
    :ok = publish(task, approved, fix_plan)

    {:ok, task} = task |> Task.changeset(%{marked_ready_at: nil, marked_ready_by_id: nil}) |> Repo.update()
    {:ok, task} = Pipeline.enter_stage(task, :engineer, start: false)
    {:ok, _job} = Oban.insert(StartEngineer.new(%{task_id: task.id}))

    name = if user, do: user.name || user.login, else: "Rail"
    :ok = write_fix_plan(task, %{fix_plan | approved_by: name, approved_at: DateTime.utc_now()})
    task
  end

  defp ticket_fields(nil), do: nil
  defp ticket_fields(%Round.Ticket{} = ticket), do: Map.take(ticket, [:title, :description, :priority, :estimate])

  defp amend(changeset, %FixPlan{title: nil, description: nil}), do: changeset

  defp amend(changeset, %FixPlan{} = fix_plan) do
    ticket = Ecto.Changeset.get_field(changeset, :ticket) || %Round.Ticket{}

    Ecto.Changeset.put_embed(changeset, :ticket, %{
      Map.from_struct(ticket)
      | title: fix_plan.title || ticket.title,
        description: fix_plan.description || ticket.description
    })
  end

  defp publish(%Task{}, %Round{}, %FixPlan{title: nil, description: nil, design_changed: false}), do: :ok

  defp publish(%Task{issue: %Issue{} = issue} = task, %Round{}, %FixPlan{} = fix_plan) do
    [description | section] = String.split(issue.description || "", "\n\n## Design: ", parts: 2)

    design =
      if fix_plan.design_changed,
        do: design_section(task),
        else: Enum.map_join(section, &("\n\n## Design: " <> &1))

    attrs = %{title: fix_plan.title, description: (fix_plan.description || description) <> design}
    {:ok, _issue} = Issues.update_issue(issue, Map.reject(attrs, fn {_field, value} -> is_nil(value) end))
    :ok
  end

  defp design_section(%Task{issue: %Issue{} = issue} = task) do
    case Pipeline.read_design(task) do
      %{picked: key, options: options} when is_binary(key) ->
        "\n\n" <> publish_design(task, issue, Enum.find(options, &(&1.key == key)))

      _no_pick ->
        ""
    end
  end
end
