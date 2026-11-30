defmodule Rail.Projects.Actions.ReadEnvFileTest do
  use Rail.DataCase, async: true

  alias Rail.Projects
  alias Rail.Projects.Schemas.EnvFile
  alias Rail.Projects.Schemas.EnvFile.Variable
  alias Rail.Projects.Schemas.Project

  test "an admin reads the variables the project's sandbox env sets, never the clone's .env" do
    clone = Path.join(System.tmp_dir!(), "rail_read_env_clone_#{System.unique_integer([:positive])}")
    File.mkdir_p!(clone)
    on_exit(fn -> File.rm_rf(clone) end)
    File.write!(Path.join(clone, ".env"), "PROD_KEY=never\n")
    project = %Project{clone_path: clone, sandbox_env: "# Sandbox\nFOO=bar\nexport BAZ='q'\n"}

    assert {:ok, %EnvFile{variables: [%Variable{name: "FOO", value: "bar"}, %Variable{name: "BAZ", value: "'q'"}]}} =
             Projects.read_env_file(temp_user_scope(admin: true), project)
  end

  test "a project with no sandbox env has no variables" do
    assert {:ok, %EnvFile{variables: []}} = Projects.read_env_file(temp_user_scope(admin: true), %Project{})
  end

  test "someone who is not an admin cannot read it" do
    assert {:error, :not_authorized} =
             Projects.read_env_file(temp_user_scope(admin: false), %Project{sandbox_env: "FOO=bar\n"})
  end
end
