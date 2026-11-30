defmodule Rail.Initiatives.Actions.FindInitiativeTest do
  use Rail.DataCase, async: true

  alias Rail.Initiatives
  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Projects

  setup do
    [local, other] =
      for name <- ["Found", "Elsewhere"] do
        key = "FI#{System.unique_integer([:positive])}"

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

    %{local: local, other: other, key: local.key, suffix: local.key}
  end

  test "finds the project's initiative by name in any case and with spaces around it", %{local: local, suffix: suffix} do
    {:ok, %{id: credo_id}} = Initiatives.create_initiative(system_scope(), [local], %{name: "Credo #{suffix}"})

    assert {:ok, %Initiative{id: ^credo_id}} =
             Initiatives.find_initiative(system_scope(), "  credo #{String.downcase(suffix)} ", project: local)
  end

  test "an unknown name names the project's initiatives, or says it has none", %{local: local, key: key} do
    none = "names none: there are no initiatives in #{key}"
    assert {:error, {:invalid, :initiative, ^none}} = Initiatives.find_initiative(system_scope(), "Credo", project: local)

    {:ok, _credo} = Initiatives.create_initiative(system_scope(), [local], %{name: "Credo #{key}"})
    {:ok, _payroll} = Initiatives.create_initiative(system_scope(), [local], %{name: "Payroll #{key}"})

    listed = "is not one in #{key}: Credo #{key}, Payroll #{key}"

    assert {:error, {:invalid, :initiative, ^listed}} =
             Initiatives.find_initiative(system_scope(), "Credo", project: local)
  end

  test "with a project, one spanning it and another project is found, and one only elsewhere is not", %{
    local: local,
    other: other,
    suffix: suffix
  } do
    {:ok, %{id: shared_id}} = Initiatives.create_initiative(system_scope(), [local, other], %{name: "Shared #{suffix}"})
    {:ok, _theirs} = Initiatives.create_initiative(system_scope(), [other], %{name: "Theirs #{suffix}"})

    assert {:ok, %Initiative{id: ^shared_id}} =
             Initiatives.find_initiative(system_scope(), "Shared #{suffix}", project: local)

    assert {:error, {:invalid, :initiative, "is not one in " <> _listed}} =
             Initiatives.find_initiative(system_scope(), "Theirs #{suffix}", project: local)
  end

  test "with no project, finds among every initiative the scope can open", %{local: local, other: other, suffix: suffix} do
    {:ok, %{id: mine_id}} = Initiatives.create_initiative(system_scope(), [local], %{name: "Mine #{suffix}"})
    {:ok, _theirs} = Initiatives.create_initiative(system_scope(), [other], %{name: "Theirs #{suffix}"})
    scope = user_scope(project_ids: [local.id])

    assert {:ok, %Initiative{id: ^mine_id}} = Initiatives.find_initiative(scope, "mine #{suffix}")

    listed = "is not one you can open: Mine #{suffix}"
    assert {:error, {:invalid, :initiative, ^listed}} = Initiatives.find_initiative(scope, "Theirs #{suffix}")

    assert {:error, {:invalid, :initiative, "names none: there are no initiatives you can open"}} =
             Initiatives.find_initiative(temp_user_scope(project_ids: []), "Mine #{suffix}")
  end
end
