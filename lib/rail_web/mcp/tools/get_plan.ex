defmodule RailWeb.Mcp.Tools.GetPlan do
  @moduledoc """
  Reads a task's rounds newest first, each plan with its ticket, design and who sent and approved it, plus the task's
  stage, branch, pull request and Review's unapproved fix plan. Takes a ticket's identifier, or a task's id or link.
  """

  use Anubis.Server.Component, type: :tool, annotations: %{readOnlyHint: true}

  import RailWeb.Utils.McpErrorResponse

  alias Anubis.Server.Response
  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Scope
  alias Rail.Users
  alias RailWeb.Mcp.PlanJSON

  @task_id ~r{(?:\A|/tasks/)(tsk_[0-9a-z]+)}

  schema do
    field :identifier, {:required, :string},
      description: "A ticket's identifier, such as RAIL-12, or a task's id or link, such as tsk_… or its /tasks/ address."
  end

  @impl true
  def execute(%{identifier: identifier}, %{assigns: %{current_scope: scope}} = frame) do
    case find_task(scope, String.trim(identifier)) do
      {:ok, %Task{} = task, tasks} ->
        fix_plan = Pipeline.read_fix_plan(task)
        rounds = task |> Pipeline.list_rounds() |> Enum.reverse()
        ids = for round <- rounds, id <- [round.ready_by_id, round.approved_by_id], is_binary(id), uniq: true, do: id
        logins = scope |> Users.list_users_by_ids(ids) |> Map.new(&{&1.id, &1.login})

        plan = %{
          task: task,
          other_tasks: Enum.reject(tasks, &(&1.id == task.id)),
          fix_plan: calculate_waiting(fix_plan, rounds),
          rounds: rounds,
          logins: logins
        }

        {:reply, Response.json(Response.tool(), PlanJSON.show(plan)), frame}

      {:error, reason} ->
        {:reply, mcp_error_response(reason), frame}
    end
  end

  defp find_task(scope, input) do
    child = URI.decode_query(URI.parse(input).query || "")["child"]

    case {child, Regex.run(@task_id, input)} do
      {child, _task_id} when is_binary(child) -> find_newest(scope, child)
      {nil, [_match, id]} -> find_by_id(scope, id)
      {nil, nil} -> find_newest(scope, input)
    end
  end

  defp find_by_id(scope, id) do
    with {:ok, %Task{} = task} <- Pipeline.get_task(id),
         true <- Scope.can_access_project?(scope, task.project_id) do
      {:ok, task, list_ticket_tasks(task.project_id, task.issue_id)}
    else
      _missing_or_out_of_reach -> {:error, {:task_not_found, id}}
    end
  end

  defp find_newest(scope, identifier) do
    with {:ok, issue} <- Issues.find_issue(scope, identifier),
         [%Task{} = task | _earlier] = tasks <- list_ticket_tasks(issue.project_id, issue.id) do
      {:ok, %{task | issue: issue}, tasks}
    else
      {:error, :not_found} -> {:error, {:issue_not_found, identifier}}
      [] -> {:error, {:not_started, identifier}}
    end
  end

  defp list_ticket_tasks(project_id, issue_id) do
    Pipeline.list_tasks(
      project_id: project_id,
      issue_id: issue_id,
      include_cleaned_up: true,
      order_by: [desc: :inserted_at, desc: :id]
    )
  end

  defp calculate_waiting(%FixPlan{approved_at: nil, saved_at: %DateTime{} = saved_at}, [
         %Round{plan_saved_at: saved_at} | _older
       ]), do: nil

  defp calculate_waiting(%FixPlan{approved_at: nil} = fix_plan, _rounds), do: fix_plan
  defp calculate_waiting(_approved_or_none, _rounds), do: nil
end
