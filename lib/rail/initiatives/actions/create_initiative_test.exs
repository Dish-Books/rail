defmodule Rail.Initiatives.Actions.CreateInitiativeTest do
  use Rail.DataCase, async: true

  alias Rail.Initiatives
  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Projects

  setup do
    Phoenix.PubSub.subscribe(Rail.PubSub, "initiatives")
    key = "CI#{System.unique_integer([:positive])}"

    {:ok, other} =
      Projects.create_project(system_scope(), %{
        name: "Other",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        clone_path: "/tmp/#{key}"
      })

    %{name: "Credo #{System.unique_integer([:positive])}", other: other}
  end

  test "creates the initiative in the project and broadcasts it", %{project: %{id: project_id} = project, name: name} do
    assert {:ok, %Initiative{projects: [%{id: ^project_id}], name: ^name, notes: "", expected_on: ~D[2026-12-12]}} =
             Initiatives.create_initiative(user_scope(project_ids: [project_id]), [project], %{
               "name" => name,
               "expected_on" => "2026-12-12",
               "project_id" => "prj_elsewhere"
             })

    assert_receive {:initiatives_changed, ^project_id}
  end

  test "creates one spanning several projects, broadcasting for each", %{
    project: %{id: project_id} = project,
    other: %{id: other_id} = other,
    name: name
  } do
    scope = user_scope(project_ids: [project_id, other_id])

    assert {:ok, %Initiative{id: id}} = Initiatives.create_initiative(scope, [project, other, project], %{name: name})
    assert {:ok, %Initiative{projects: projects}} = Initiatives.get_initiative(scope, id)
    assert Enum.sort(Enum.map(projects, & &1.id)) == Enum.sort([project_id, other_id])
    assert_receive {:initiatives_changed, ^project_id}
    assert_receive {:initiatives_changed, ^other_id}
  end

  test "a name any initiative has, in any case, is the changeset's error", %{project: project, other: other, name: name} do
    {:ok, _initiative} = Initiatives.create_initiative(system_scope(), [project], %{name: name})

    assert {:error, changeset} = Initiatives.create_initiative(system_scope(), [other], %{name: String.upcase(name)})
    assert %{name: ["is already an initiative"]} = errors_on(changeset)
  end

  test "no projects is the changeset's error", %{name: name} do
    assert {:error, changeset} = Initiatives.create_initiative(system_scope(), [], %{name: name})
    assert %{projects: ["must include at least one project"]} = errors_on(changeset)
  end

  test "a project the scope cannot open is not found, and nothing is created", %{
    project: project,
    other: other,
    name: name
  } do
    assert {:error, :not_found} =
             Initiatives.create_initiative(user_scope(project_ids: [project.id]), [project, other], %{name: name})

    refute_received {:initiatives_changed, _project_id}
  end
end
