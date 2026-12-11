defmodule RailWeb.Mcp.Server do
  @moduledoc """
  Rail's MCP server for people's own Claude, mounted at `/mcp` behind `RailWeb.Plugs.OAuth`. The transport copies the
  conn's assigns into each request's frame, so a tool reads the person from `frame.assigns.current_scope`.
  """

  use Anubis.Server,
    name: "rail",
    version: "1.0.0",
    capabilities: [:tools],
    instructions:
      "Rail tracks tickets in projects named by a key, such as RAIL in RAIL-12. Start with list_projects to see the keys. " <>
        "Each project plans in cycles: list_cycles shows the current one. " <>
        "Work that spans cycles, and can span projects, is grouped in initiatives: list_initiatives shows them, " <>
        "get_initiative reads one with its tickets, and create_initiative, update_initiative, delete_initiative and " <>
        "post_initiative_update manage them. " <>
        "start_task starts a ticket's task as its Plan button does: its first stage, or Review on its linked pull " <>
        "request. " <>
        "A ticket's task is reviewed in Rail: list_tasks finds tasks, such as yours at review or, with waiting, " <>
        "those waiting on you now; get_plan reads a task's plan round by round, from its ticket's identifier or the " <>
        "task's link; list_findings reads what Review found on one, and decide_finding rules on a finding."

  component(RailWeb.Mcp.Tools.ListProjects)
  component(RailWeb.Mcp.Tools.ListCycles)
  component(RailWeb.Mcp.Tools.ListInitiatives)
  component(RailWeb.Mcp.Tools.GetInitiative)
  component(RailWeb.Mcp.Tools.CreateInitiative)
  component(RailWeb.Mcp.Tools.UpdateInitiative)
  component(RailWeb.Mcp.Tools.DeleteInitiative)
  component(RailWeb.Mcp.Tools.PostInitiativeUpdate)
  component(RailWeb.Mcp.Tools.SearchIssues)
  component(RailWeb.Mcp.Tools.ListIssues)
  component(RailWeb.Mcp.Tools.GetIssue)
  component(RailWeb.Mcp.Tools.CreateIssue)
  component(RailWeb.Mcp.Tools.UpdateIssue)
  component(RailWeb.Mcp.Tools.CreateComment)
  component(RailWeb.Mcp.Tools.StartTask)
  component(RailWeb.Mcp.Tools.ListTasks)
  component(RailWeb.Mcp.Tools.GetPlan)
  component(RailWeb.Mcp.Tools.ListFindings)
  component(RailWeb.Mcp.Tools.DecideFinding)

  @impl true
  def init(_client_info, frame), do: {:ok, frame}
end
