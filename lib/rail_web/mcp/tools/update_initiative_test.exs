defmodule RailWeb.Mcp.Tools.UpdateInitiativeTest do
  use Rail.DataCase, async: true

  alias Rail.Initiatives
  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Projects
  alias Rail.Scope
  alias Rail.Users

  setup do
    [local, second, other] =
      for name <- ["Changed", "Joined", "Hidden"] do
        key = "MUN#{System.unique_integer([:positive])}"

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

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "mun_#{local.key}",
        login: "mun_#{local.key}",
        name: "Mun",
        email: "#{local.key}@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [local.id, second.id]})

    {:ok, initiative} =
      Initiatives.create_initiative(system_scope(), [local], %{
        name: "Credo #{local.key}",
        notes: "Kept",
        expected_on: ~D[2026-12-12]
      })

    %{local: local, second: second, other: other, initiative: initiative, scope: Scope.for_user(user)}
  end

  test "changes only the fields sent, and an empty date clears it", %{local: local, initiative: initiative, scope: scope} do
    name = "Credo exclusions #{local.key}"

    assert {:ok, %{"initiative" => %{"name" => ^name, "notes" => "Kept", "expected_on" => nil}}} =
             call_mcp_tool(scope, "update_initiative", %{
               "initiative" => initiative.name,
               "name" => name,
               "expected_on" => "",
               "notes" => nil
             })
  end

  test "projects replaces the list, and tickets of a project left out leave it", %{
    local: local,
    second: %{key: second_key} = second,
    initiative: initiative,
    scope: scope
  } do
    {:ok, ours} = Issues.create_issue(system_scope(), local, %{title: "Ours"})
    {:ok, %{id: ours_id}} = Issues.set_issue_initiative(system_scope(), ours, initiative.id)

    keys = Enum.sort([local.key, second.key])

    assert {:ok, %{"initiative" => %{"projects" => ^keys, "total" => 1}}} =
             call_mcp_tool(scope, "update_initiative", %{
               "initiative" => initiative.name,
               "projects" => [local.key, second.key]
             })

    assert {:ok, %{"initiative" => %{"projects" => [^second_key], "total" => 0}}} =
             call_mcp_tool(scope, "update_initiative", %{"initiative" => initiative.name, "projects" => [second.key]})

    assert %Issue{initiative_id: nil} = Repo.get!(Issue, ours_id)
  end

  test "no projects, or one the person cannot open, is refused and changes nothing", %{
    local: local,
    other: other,
    initiative: %{id: id, name: name} = initiative,
    scope: scope
  } do
    assert {:error, "projects must name at least one project."} =
             call_mcp_tool(scope, "update_initiative", %{
               "initiative" => initiative.name,
               "name" => "Renamed #{local.key}",
               "projects" => []
             })

    assert {:error, "No project you can open has that key or name. Yours are: " <> _keys} =
             call_mcp_tool(scope, "update_initiative", %{
               "initiative" => initiative.name,
               "name" => "Renamed #{local.key}",
               "projects" => [other.key]
             })

    assert %Initiative{name: ^name} = Repo.get!(Initiative, id)
  end

  test "one spanning a project the person cannot open cannot be changed", %{
    local: local,
    other: other,
    initiative: initiative,
    scope: scope
  } do
    {:ok, _initiative} = Initiatives.set_initiative_projects(system_scope(), initiative, [local, other])

    assert {:error, "That initiative spans a project you can't open, so only someone who can open all of them" <> _rest} =
             call_mcp_tool(scope, "update_initiative", %{"initiative" => initiative.name, "notes" => "Mine now"})
  end

  test "an unknown initiative names the ones there are", %{initiative: initiative, scope: scope} do
    message = "initiative is not one you can open: #{initiative.name}."

    assert {:error, ^message} = call_mcp_tool(scope, "update_initiative", %{"initiative" => "Nope", "notes" => "x"})
  end
end
