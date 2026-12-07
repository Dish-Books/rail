defmodule RailWeb.Mcp.Tools.StartTask do
  @moduledoc """
  Starts a ticket's task as you, as its Plan button does: at the ticket's first stage, usually Plan, or at Review by
  adopting its linked pull request. A ticket that already has a task gets that task back, and nothing new starts.
  """

  use Anubis.Server.Component, type: :tool

  import RailWeb.Utils.McpErrorResponse
  import RailWeb.Utils.StartIssue

  alias Anubis.Server.Response
  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias RailWeb.Mcp.TaskJSON

  schema do
    field :identifier, {:required, :string}, description: "The ticket's identifier, such as RAIL-12."
  end

  @impl true
  def execute(%{identifier: identifier}, %{assigns: %{current_scope: scope}} = frame) do
    with {:ok, %Issue{} = issue} <- find_open_issue(scope, identifier),
         {:ok, %Task{}} <-
           Rail.TaskSupervisor
           |> Elixir.Task.Supervisor.async_nolink(fn -> start_issue(scope, issue.id) end)
           |> Elixir.Task.await(:infinity) do
      [%Task{} = task] =
        Pipeline.list_tasks(project_id: issue.project_id, issue_id: issue.id, preload: [issue: :owner_user])

      wait = [project_id: issue.project_id, task_id: task.id] |> Pipeline.list_waits() |> List.first()
      {:reply, Response.json(Response.tool(), TaskJSON.show(%{task: task, wait: wait})), frame}
    else
      {:error, reason} -> {:reply, mcp_error_response(reason), frame}
    end
  end

  defp find_open_issue(scope, identifier) do
    case Issues.find_issue(scope, identifier) do
      {:ok, %Issue{} = issue} ->
        if Issue.finished_state?(issue.state),
          do: {:error, {:issue_finished, issue.identifier, issue.state}},
          else: {:ok, issue}

      {:error, :not_found} ->
        {:error, {:issue_not_found, identifier}}
    end
  end
end
