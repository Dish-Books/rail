defmodule RailWeb.Utils.UpdateSubIssues do
  @moduledoc """
  Hands a change a page heard to its `RailWeb.Components.SubIssues`, which decides whether to read again.
  """
  import Phoenix.LiveView, only: [send_update: 2]

  alias Rail.Issues.Schemas.Issue
  alias RailWeb.Components.SubIssues

  def update_sub_issues(%Issue{} = issue, changes) when is_list(changes) do
    if Issue.calculate_children(issue) != [], do: send_update(SubIssues, [id: "issue-sub-issues"] ++ changes)
    :ok
  end

  def update_sub_issues(nil, _changes), do: :ok
end
