defmodule Rail.Projects.Actions.SaveEnvFileTest do
  use Rail.DataCase, async: true

  alias Rail.Projects
  alias Rail.Projects.Schemas.Project

  setup do
    unique = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Save Env #{unique}",
        github_repo: "example/save-env-#{unique}",
        github_installation_id: 1,
        default_branch: "main",
        key: "SE#{unique}"
      })

    %{project: project |> Project.env_file_changeset("OLD=1\n") |> Repo.update!()}
  end

  test "an admin saves the rows as one NAME=value line each, in order, encrypted on the project's row", %{
    project: project
  } do
    assert {:ok, %{written: 0, refused: []}} =
             Projects.save_env_file(temp_user_scope(admin: true), project, %{
               "variables" => %{
                 "0" => %{"name" => "ZED", "value" => "\"quoted\""},
                 "1" => %{"name" => "ALPHA", "value" => ""}
               }
             })

    assert %Project{env_file: "ZED=\"quoted\"\nALPHA=\n"} = Repo.reload!(project)

    assert [[stored]] = Repo.query!("SELECT env_file FROM projects WHERE id = $1", [project.id]).rows
    refute stored =~ "ZED"
  end

  test "a save is announced on projects for the pages showing the project", %{project: %{id: project_id} = project} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "projects")

    assert {:ok, %{written: 0}} =
             Projects.save_env_file(temp_user_scope(admin: true), project, %{
               "variables" => %{"0" => %{"name" => "FOO", "value" => "1"}}
             })

    assert_received {:project_changed, ^project_id}
  end

  test "rows with a repeated name are refused and nothing is saved", %{project: project} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "projects")

    assert {:error, %Ecto.Changeset{} = changeset} =
             Projects.save_env_file(temp_user_scope(admin: true), project, %{
               "variables" => %{"0" => %{"name" => "FOO", "value" => "1"}, "1" => %{"name" => "FOO", "value" => "2"}}
             })

    assert %{variables: [%{}, %{name: ["FOO is already set above"]}]} = errors_on(changeset)
    assert %Project{env_file: "OLD=1\n"} = Repo.reload!(project)
    refute_received {:project_changed, _project_id}
  end

  test "someone who is not an admin cannot save it", %{project: project} do
    assert {:error, :not_authorized} =
             Projects.save_env_file(temp_user_scope(admin: false), project, %{
               "variables" => %{"0" => %{"name" => "FOO", "value" => "1"}}
             })

    assert %Project{env_file: "OLD=1\n"} = Repo.reload!(project)
  end
end
