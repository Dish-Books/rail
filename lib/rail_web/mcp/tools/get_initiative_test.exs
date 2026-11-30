defmodule RailWeb.Mcp.Tools.GetInitiativeTest do
  use Rail.DataCase, async: true

  alias Rail.Initiatives
  alias Rail.Issues
  alias Rail.Projects
  alias Rail.Scope
  alias Rail.Users

  @done %{id: "done", name: "Done", state: :done}

  setup do
    [local, other] =
      for name <- ["Read", "Hidden"] do
        key = "MGI#{System.unique_integer([:positive])}"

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
        github_id: "mgi_#{local.key}",
        login: "mgi_#{local.key}",
        name: "Mgi",
        email: "#{local.key}@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [local.id]})
    %{local: local, other: other, user: user, scope: Scope.for_user(user)}
  end

  test "reads the initiative with its notes, tickets the person can open and newest updates", %{
    local: %{key: key} = local,
    other: %{key: other_key} = other,
    user: %{login: login},
    scope: scope
  } do
    stub(Date, :utc_today, fn -> ~D[2026-11-23] end)
    name = "Credo exclusions #{key}"

    {:ok, initiative} =
      Initiatives.create_initiative(system_scope(), [local, other], %{
        name: name,
        notes: "Take every module off.",
        expected_on: ~D[2026-12-12]
      })

    {:ok, %{identifier: identifier} = mine} =
      Issues.create_issue(system_scope(), local, %{title: "Mine", owner_user_id: scope.user.id})

    {:ok, mine} = Issues.set_issue_initiative(system_scope(), mine, initiative.id)
    {:ok, _mine} = Issues.set_issue_status(system_scope(), mine, @done)
    {:ok, theirs} = Issues.create_issue(system_scope(), other, %{title: "Theirs"})
    {:ok, _theirs} = Issues.set_issue_initiative(system_scope(), theirs, initiative.id)
    {:ok, _brief} = Initiatives.create_update_brief(system_scope(), initiative)

    keys = Enum.sort([key, other_key])

    assert {:ok,
            %{
              "initiative" => %{
                "name" => ^name,
                "projects" => ^keys,
                "notes" => "Take every module off.",
                "percent_done" => 100,
                "done" => 1,
                "total" => 1,
                "expected_on" => "2026-12-12",
                "due" => "19 days left",
                "tickets" => [%{"identifier" => ^identifier, "title" => "Mine", "status" => "Done", "assignee" => ^login}],
                "updates" => [%{"author" => nil, "body" => "**" <> _brief, "posted_at" => _posted_at}]
              }
            }} = call_mcp_tool(scope, "get_initiative", %{"initiative" => String.upcase(name)})
  end

  test "an initiative only in a project the person cannot open names the ones they can", %{
    local: local,
    other: other,
    scope: scope
  } do
    {:ok, _mine} = Initiatives.create_initiative(system_scope(), [local], %{name: "Mine #{local.key}"})
    {:ok, _theirs} = Initiatives.create_initiative(system_scope(), [other], %{name: "Theirs #{local.key}"})

    message = "initiative is not one you can open: Mine #{local.key}."

    assert {:error, ^message} = call_mcp_tool(scope, "get_initiative", %{"initiative" => "Theirs #{local.key}"})
  end

  test "one deleted between finding and reading it says it is gone", %{local: local, scope: scope} do
    {:ok, _mine} = Initiatives.create_initiative(system_scope(), [local], %{name: "Gone #{local.key}"})
    stub(Initiatives, :get_initiative, fn _scope, _id, _opts -> {:error, :not_found} end)

    assert {:error, "That initiative is gone, or you can no longer open it."} =
             call_mcp_tool(scope, "get_initiative", %{"initiative" => "Gone #{local.key}"})
  end
end
