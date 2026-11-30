defmodule RailWeb.Mcp.Tools.CreateInitiativeTest do
  use Rail.DataCase, async: true

  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Projects
  alias Rail.Scope
  alias Rail.Users

  setup do
    [local, second, other] =
      for name <- ["Made", "Also made", "Hidden"] do
        key = "MCI#{System.unique_integer([:positive])}"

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
        github_id: "mci_#{local.key}",
        login: "mci_#{local.key}",
        name: "Mci",
        email: "#{local.key}@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [local.id, second.id]})
    %{local: local, second: second, other: other, scope: Scope.for_user(user)}
  end

  test "creates an initiative spanning the projects named, and answers with it", %{
    local: local,
    second: second,
    scope: scope
  } do
    name = "Payroll v2 #{local.key}"
    keys = Enum.sort([local.key, second.key])

    assert {:ok,
            %{
              "initiative" => %{
                "name" => ^name,
                "projects" => ^keys,
                "notes" => "Why we do it.",
                "expected_on" => "2026-12-12",
                "total" => 0,
                "tickets" => [],
                "updates" => []
              }
            }} =
             call_mcp_tool(scope, "create_initiative", %{
               "name" => name,
               "projects" => [String.downcase(local.key), second.name],
               "notes" => "Why we do it.",
               "expected_on" => "2026-12-12"
             })

    assert Repo.get_by!(Initiative, name: name)
  end

  test "a project the person cannot open is refused and nothing is created", %{local: local, other: other, scope: scope} do
    name = "Refused #{local.key}"

    assert {:error, "No project you can open has that key or name. Yours are: " <> _keys} =
             call_mcp_tool(scope, "create_initiative", %{"name" => name, "projects" => [local.key, other.key]})

    refute Repo.get_by(Initiative, name: name)
  end

  test "a taken name, no projects or a bad date say why", %{local: local, scope: scope} do
    name = "Taken #{local.key}"
    {:ok, _first} = call_mcp_tool(scope, "create_initiative", %{"name" => name, "projects" => [local.key]})

    assert {:error, "name is already an initiative."} =
             call_mcp_tool(scope, "create_initiative", %{"name" => name, "projects" => [local.key]})

    assert {:error, "projects must include at least one project."} =
             call_mcp_tool(scope, "create_initiative", %{"name" => "None #{local.key}", "projects" => []})

    assert {:error, "expected_on is invalid."} =
             call_mcp_tool(scope, "create_initiative", %{
               "name" => "Dated #{local.key}",
               "projects" => [local.key],
               "expected_on" => "soon"
             })
  end
end
