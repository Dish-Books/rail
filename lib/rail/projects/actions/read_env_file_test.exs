defmodule Rail.Projects.Actions.ReadEnvFileTest do
  use Rail.DataCase, async: true

  alias Rail.Projects
  alias Rail.Projects.Schemas.EnvFile
  alias Rail.Projects.Schemas.EnvFile.Variable
  alias Rail.Projects.Schemas.Project

  setup do
    unique = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Read Env #{unique}",
        github_repo: "example/read-env-#{unique}",
        github_installation_id: 1,
        default_branch: "main",
        key: "RE#{unique}"
      })

    %{project: project}
  end

  test "an admin reads the variables the project's .env sets, as last saved", %{project: project} do
    project |> Project.env_file_changeset("# Secrets\nFOO=bar\nexport BAZ='q'\n") |> Repo.update!()

    assert {:ok, %EnvFile{variables: [%Variable{name: "FOO", value: "bar"}, %Variable{name: "BAZ", value: "'q'"}]}} =
             Projects.read_env_file(temp_user_scope(admin: true), project)
  end

  test "a project with no .env has no variables", %{project: project} do
    assert {:ok, %EnvFile{variables: []}} = Projects.read_env_file(temp_user_scope(admin: true), project)
  end

  test "someone who is not an admin cannot read it", %{project: project} do
    project |> Project.env_file_changeset("FOO=bar\n") |> Repo.update!()

    assert {:error, :not_authorized} = Projects.read_env_file(temp_user_scope(admin: false), project)
  end
end
