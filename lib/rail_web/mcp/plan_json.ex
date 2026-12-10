defmodule RailWeb.Mcp.PlanJSON do
  @moduledoc false

  use RailWeb, :verified_routes

  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Task

  @doc "A task's plan from one read: the task, its ticket's other tasks, the fix plan waiting on approval and the rounds newest first."
  def show(%{task: %Task{} = task, other_tasks: others, fix_plan: fix_plan, rounds: rounds, logins: logins}) do
    %{
      identifier: task.issue.identifier,
      task: %{
        id: task.id,
        url: url(~p"/tasks/#{task.id}?item=plan"),
        stage: Task.stage_label(task),
        branch: branch(task),
        pull_request: task.pr_url,
        cleaned_up_at: task.cleaned_up_at
      },
      other_tasks: Enum.map(others, & &1.id),
      fix_plan: fix_plan(fix_plan),
      rounds: Enum.map(rounds, &round(&1, logins))
    }
  end

  defp branch(%Task{stage: :split}), do: nil
  defp branch(%Task{branch_name: name}), do: name

  defp fix_plan(nil), do: nil

  defp fix_plan(%FixPlan{} = fix_plan) do
    %{
      review_round: fix_plan.round,
      plan: fix_plan.plan,
      version: fix_plan.version,
      saved_at: fix_plan.saved_at,
      record_demo: fix_plan.record_demo
    }
  end

  defp round(%Round{} = round, logins) do
    %{
      number: round.number,
      plan: round.plan,
      plan_version: round.plan_version,
      plan_saved_at: round.plan_saved_at,
      ticket: round.ticket && Map.take(round.ticket, [:title, :description, :priority, :estimate]),
      record_demo: round.record_demo,
      ready_at: round.ready_at,
      ready_by: by(round.ready_at, round.ready_by_id, logins),
      approved_at: round.approved_at,
      approved_by: by(round.approved_at, round.approved_by_id, logins),
      design: round.design && %{key: round.design.key, title: round.design.title}
    }
  end

  defp by(nil, _user_id, _logins), do: nil
  defp by(%DateTime{}, nil, _logins), do: "Rail"
  defp by(%DateTime{}, user_id, logins), do: logins[user_id]
end
