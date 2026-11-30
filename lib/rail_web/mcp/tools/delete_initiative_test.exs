defmodule RailWeb.Mcp.Tools.DeleteInitiativeTest do
  use Rail.DataCase, async: true

  alias Rail.Initiatives
  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Projects

  setup do
    [local, other] =
      for name <- ["Deleted", "Hidden"] do
        key = "MDI#{System.unique_integer([:positive])}"

        {:ok, project} =
          Projects.create_project(system_scope(), %{
            name: name,
            github_repo: "example/#{key}",
            github_installation_id: 1,
            key: key,
            default_branch: "main",
            clone_path: "/tmp/#{key}"
          })

        project
      end

    %{local: local, other: other, scope: user_scope(project_ids: [local.id])}
  end

  test "deletes the initiative and leaves its tickets in none", %{local: local, scope: scope} do
    name = "Credo #{local.key}"
    {:ok, %{id: id} = initiative} = Initiatives.create_initiative(system_scope(), [local], %{name: name})
    {:ok, issue} = Issues.create_issue(system_scope(), local, %{title: "Kept"})
    {:ok, %{id: issue_id}} = Issues.set_issue_initiative(system_scope(), issue, initiative.id)

    assert {:ok, %{"deleted" => ^name}} = call_mcp_tool(scope, "delete_initiative", %{"initiative" => name})
    refute Repo.get(Initiative, id)
    assert %Issue{initiative_id: nil} = Repo.get!(Issue, issue_id)
  end

  test "one spanning a project the person cannot open is kept", %{local: local, other: other, scope: scope} do
    name = "Shared #{local.key}"
    {:ok, %{id: id}} = Initiatives.create_initiative(system_scope(), [local, other], %{name: name})

    assert {:error, "That initiative spans a project you can't open" <> _rest} =
             call_mcp_tool(scope, "delete_initiative", %{"initiative" => name})

    assert Repo.get(Initiative, id)
  end

  test "an unknown name is refused", %{scope: scope} do
    assert {:error, "initiative names none: there are no initiatives you can open."} =
             call_mcp_tool(scope, "delete_initiative", %{"initiative" => "Nope"})
  end
end
