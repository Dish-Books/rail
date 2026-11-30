defmodule Rail.Projects.Actions.SaveEnvFileTest do
  use Rail.DataCase, async: true

  alias Rail.Projects
  alias Rail.Projects.Schemas.Project

  setup do
    unique = System.unique_integer([:positive])
    clone = Path.join(System.tmp_dir!(), "rail_save_env_clone_#{unique}")
    File.mkdir_p!(clone)
    on_exit(fn -> File.rm_rf(clone) end)

    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Save env #{unique}",
        github_repo: "example/save-env-#{unique}",
        github_installation_id: 1,
        key: "SE#{unique}",
        default_branch: "main",
        clone_path: clone
      })

    project = project |> Project.sandbox_env_changeset("OLD=1\n") |> Repo.update!()
    %{project: project}
  end

  test "an admin saves the rows as the project's sandbox env, one NAME=value line each, in order", %{project: project} do
    assert {:ok, %{written: 0, refused: []}} =
             Projects.save_env_file(temp_user_scope(admin: true), project, %{
               "variables" => %{
                 "0" => %{"name" => "ZED", "value" => "\"quoted\""},
                 "1" => %{"name" => "ALPHA", "value" => ""}
               }
             })

    assert %Project{sandbox_env: "ZED=\"quoted\"\nALPHA=\n"} = Repo.reload!(project)
    refute File.exists?(Path.join(project.clone_path, ".env"))
  end

  test "rows with a repeated name are refused and nothing is saved", %{project: project} do
    assert {:error, %Ecto.Changeset{} = changeset} =
             Projects.save_env_file(temp_user_scope(admin: true), project, %{
               "variables" => %{"0" => %{"name" => "FOO", "value" => "1"}, "1" => %{"name" => "FOO", "value" => "2"}}
             })

    assert %{variables: [%{}, %{name: ["FOO is already set above"]}]} = errors_on(changeset)
    assert %Project{sandbox_env: "OLD=1\n"} = Repo.reload!(project)
  end

  test "someone who is not an admin cannot save it", %{project: project} do
    assert {:error, :not_authorized} =
             Projects.save_env_file(temp_user_scope(admin: false), project, %{
               "variables" => %{"0" => %{"name" => "FOO", "value" => "1"}}
             })

    assert %Project{sandbox_env: "OLD=1\n"} = Repo.reload!(project)
  end
end
