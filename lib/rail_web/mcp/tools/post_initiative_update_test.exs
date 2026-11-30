defmodule RailWeb.Mcp.Tools.PostInitiativeUpdateTest do
  use Rail.DataCase, async: true

  alias Rail.Initiatives
  alias Rail.Initiatives.Schemas.InitiativeComment
  alias Rail.Projects

  setup do
    [local, other] =
      for name <- ["Posted", "Hidden"] do
        key = "MPU#{System.unique_integer([:positive])}"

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

    %{local: local, other: other}
  end

  test "posts where the initiative stands as an update", %{local: local} do
    name = "Credo #{local.key}"
    {:ok, %{id: id}} = Initiatives.create_initiative(system_scope(), [local], %{name: name})

    assert {:ok, %{"update" => %{"initiative" => ^name, "body" => "**" <> _rest = body, "posted_at" => _at}}} =
             call_mcp_tool(system_scope(), "post_initiative_update", %{"initiative" => name})

    assert %InitiativeComment{body: ^body} = Repo.get_by!(InitiativeComment, initiative_id: id)
  end

  test "one spanning a project the person cannot open posts nothing", %{local: local, other: other} do
    name = "Shared #{local.key}"
    {:ok, %{id: id}} = Initiatives.create_initiative(system_scope(), [local, other], %{name: name})

    assert {:error, "That initiative spans a project you can't open" <> _rest} =
             call_mcp_tool(user_scope(project_ids: [local.id]), "post_initiative_update", %{"initiative" => name})

    refute Repo.get_by(InitiativeComment, initiative_id: id)
  end

  test "an unknown name is refused", %{local: local} do
    assert {:error, "initiative names none: " <> _rest} =
             call_mcp_tool(user_scope(project_ids: [local.id]), "post_initiative_update", %{"initiative" => "Nope"})
  end
end
