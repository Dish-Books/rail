defmodule RailWeb.Utils.HandleIssueEvent do
  @moduledoc """
  The events `RailWeb.Components.IssueView` raises for its owner menu, cycle and initiative menus, comments and the
  issue's properties and relations, for every LiveView that renders it. Each passes how it reloads the issue afterwards.
  """
  import Phoenix.Component, only: [assign: 3, update: 3]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue

  def handle_issue_event(_event, _params, %{assigns: %{issue: nil}} = socket, _reload), do: socket

  def handle_issue_event("filter_assignees", %{"q" => query}, socket, _reload) do
    assign(socket, :assignee_query, query)
  end

  def handle_issue_event("assign", %{"user_id" => ""}, socket, reload), do: assign_owner(socket, nil, reload)

  def handle_issue_event("assign", %{"user_id" => user_id}, socket, reload) do
    if Enum.any?(socket.assigns.assignees, &(&1.id == user_id)),
      do: assign_owner(socket, user_id, reload),
      else: socket
  end

  def handle_issue_event("set_cycle", %{"cycle_id" => cycle_id}, socket, reload) do
    %{issue: issue, current_scope: scope} = socket.assigns

    case Issues.set_issue_cycle(scope, issue, if(cycle_id == "", do: nil, else: cycle_id)) do
      {:ok, _issue} -> reload.(socket)
      {:error, _reason} -> put_flash(socket, :error, "Could not change the cycle")
    end
  end

  def handle_issue_event("set_initiative", %{"initiative_id" => initiative_id}, socket, reload) do
    %{issue: issue, current_scope: scope} = socket.assigns

    case Issues.set_issue_initiative(scope, issue, if(initiative_id == "", do: nil, else: initiative_id)) do
      {:ok, _issue} -> reload.(socket)
      {:error, _reason} -> put_flash(socket, :error, "Could not change the initiative")
    end
  end

  def handle_issue_event("draft_comment", _params, socket, _reload), do: socket

  def handle_issue_event("comment", %{"body" => body} = params, socket, reload) do
    case String.trim(body) do
      "" -> socket
      body -> post_comment(socket, %{body: body, parent_id: params["parent_id"]}, reload)
    end
  end

  def handle_issue_event("edit_issue", params, %{assigns: %{issue: issue, current_scope: scope}} = socket, reload) do
    case Issues.edit_issue(scope, issue, Map.take(params, ["title", "priority", "estimate"])) do
      {:ok, _issue} -> reload.(socket)
      {:error, _reason} -> socket
    end
  end

  def handle_issue_event(
        "remove_relation",
        %{"blocker_id" => blocker_id, "blocked_id" => blocked_id},
        %{assigns: %{issue: issue, current_scope: scope, blockers: blockers}} = socket,
        _reload
      ) do
    shown = [issue | for(%{issue: related} <- (blockers && blockers.blocked_by ++ blockers.blocks) || [], do: related)]

    with %Issue{} = blocker <- Enum.find(shown, &(&1.id == blocker_id)),
         %Issue{} = blocked <- Enum.find(shown, &(&1.id == blocked_id)),
         true <- issue.id in [blocker_id, blocked_id] do
      Issues.unblock_issue(scope, blocker, blocked)
      socket
    else
      _not_shown -> socket
    end
  end

  defp assign_owner(%{assigns: %{issue: issue, current_scope: scope}} = socket, owner_user_id, reload) do
    case Issues.assign_issue(scope, issue, owner_user_id) do
      {:ok, _issue} -> socket |> assign(:assignee_query, "") |> reload.()
      {:error, _reason} -> put_flash(socket, :error, "Could not change the assignee")
    end
  end

  defp post_comment(%{assigns: %{issue: issue, current_scope: scope}} = socket, attrs, reload) do
    case Issues.comment(scope, issue, attrs) do
      {:ok, _comment} ->
        socket
        |> update(:comment_nonce, &Map.update(&1, attrs.parent_id || "issue", 1, fn nonce -> nonce + 1 end))
        |> reload.()

      {:error, _reason} ->
        put_flash(socket, :error, "Could not post the comment")
    end
  end
end
