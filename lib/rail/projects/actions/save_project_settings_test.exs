defmodule Rail.Projects.Actions.SaveProjectSettingsTest do
  use Rail.DataCase, async: true

  alias Rail.Projects
  alias Rail.Projects.Schemas.Project

  setup do
    unique = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Settings #{unique}",
        github_repo: "example/settings-#{unique}",
        github_installation_id: 1,
        default_branch: "main",
        key: "ST#{unique}"
      })

    stub_slack(team_id: "T#{unique}")

    {:ok, workspace} =
      Projects.create_slack_workspace(system_scope(), %{"name" => "Acme", "token" => "xoxb-bot", "app_token" => "xapp"})

    %{
      project: project |> Project.env_file_changeset("OLD=1\n") |> Repo.update!(),
      workspace: workspace,
      unique: unique
    }
  end

  test "an admin saves the fields, the Slack channels and the .env rows in one call", %{
    project: project,
    workspace: %{id: workspace_id},
    unique: unique
  } do
    channel = "C#{unique}"

    assert {:ok,
            %{
              project: %Project{ci_command: "mise run ci", slack_channels: [%{external_id: ^channel, external: true}]},
              env_file: {:ok, %{written: 0, refused: []}}
            }} =
             Projects.save_project_settings(temp_user_scope(admin: true), project, %{
               project: %{
                 "ci_command" => "mise run ci",
                 "slack_channels" => [
                   %{
                     "external_id" => channel,
                     "name" => "rail-feedback",
                     "slack_workspace_id" => workspace_id,
                     "external" => true
                   }
                 ]
               },
               env_file: %{"variables" => %{"0" => %{"name" => "NEW", "value" => "2"}}}
             })

    assert %Project{ci_command: "mise run ci", env_file: "NEW=2\n"} = Repo.reload!(project)
    assert [%{external_id: ^channel, name: "rail-feedback"}] = Projects.list_slack_channels(project)
  end

  test "with no .env rows given the file stays as it was and no outcome is reported for it", %{project: project} do
    assert {:ok, %{project: %Project{name: "Renamed"}, env_file: nil}} =
             Projects.save_project_settings(temp_user_scope(admin: true), project, %{
               project: %{"name" => "Renamed"},
               env_file: nil
             })

    assert %Project{name: "Renamed", env_file: "OLD=1\n"} = Repo.reload!(project)
  end

  test "a bad field and a repeated .env name come back together, and nothing is saved", %{project: project} do
    assert {:error, %{project: %Ecto.Changeset{} = changeset, env_file: %Ecto.Changeset{} = env_changeset}} =
             Projects.save_project_settings(temp_user_scope(admin: true), project, %{
               project: %{"name" => "", "ci_command" => "mise run ci"},
               env_file: %{
                 "variables" => %{"0" => %{"name" => "FOO", "value" => "1"}, "1" => %{"name" => "FOO", "value" => "2"}}
               }
             })

    assert %{name: ["can't be blank"]} = errors_on(changeset)
    assert %{variables: [%{}, %{name: ["FOO is already set above"]}]} = errors_on(env_changeset)
    assert %Project{name: "Settings " <> _unique, ci_command: nil, env_file: "OLD=1\n"} = Repo.reload!(project)
  end

  test "a .env error alone saves no field either", %{project: project} do
    assert {:error, %{project: %Ecto.Changeset{valid?: true}, env_file: %Ecto.Changeset{valid?: false}}} =
             Projects.save_project_settings(temp_user_scope(admin: true), project, %{
               project: %{"ci_command" => "mise run ci"},
               env_file: %{"variables" => %{"0" => %{"name" => "not a name"}}}
             })

    assert %Project{ci_command: nil, env_file: "OLD=1\n"} = Repo.reload!(project)
  end

  test "a channel another project holds is refused by the database, and the .env is not written", %{
    project: project,
    workspace: workspace,
    unique: unique
  } do
    {:ok, other} =
      Projects.create_project(system_scope(), %{
        name: "Other #{unique}",
        github_repo: "example/other-#{unique}",
        github_installation_id: 2,
        default_branch: "main",
        key: "OT#{unique}"
      })

    held = %{"external_id" => "C#{unique}", "name" => "held", "slack_workspace_id" => workspace.id}
    {:ok, _other} = Projects.update_project(system_scope(), other, %{"slack_channels" => [held]})

    assert {:error, %{project: %Ecto.Changeset{} = changeset, env_file: %Ecto.Changeset{valid?: true}}} =
             Projects.save_project_settings(temp_user_scope(admin: true), project, %{
               project: %{"ci_command" => "mise run ci", "slack_channels" => [held]},
               env_file: %{"variables" => %{"0" => %{"name" => "NEW", "value" => "2"}}}
             })

    assert %{slack_channels: [%{external_id: ["is connected to another project"]}]} = errors_on(changeset)
    assert %Project{ci_command: nil, env_file: "OLD=1\n"} = Repo.reload!(project)
  end

  test "someone who is not an admin cannot save it", %{project: project} do
    assert {:error, :not_authorized} =
             Projects.save_project_settings(temp_user_scope(admin: false), project, %{
               project: %{"name" => "Renamed"},
               env_file: %{"variables" => %{"0" => %{"name" => "FOO", "value" => "1"}}}
             })

    assert %Project{env_file: "OLD=1\n"} = Repo.reload!(project)
  end
end
