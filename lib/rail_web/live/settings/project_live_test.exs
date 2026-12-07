defmodule RailWeb.Settings.ProjectLiveTest do
  use RailWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Scope
  alias Rail.Users
  alias Rail.Users.Schemas.User

  setup %{conn: conn} do
    id = System.unique_integer([:positive])

    {:ok, %User{} = admin} =
      Users.register_oauth_user(%{
        github_id: "admin_gh_#{id}",
        login: "admin_user_#{id}",
        name: "Admin User #{id}",
        email: "admin_#{id}@example.com",
        avatar_url: "https://example.com/avatar_#{id}.png",
        admin: true
      })

    {:ok, %User{} = regular} =
      Users.register_oauth_user(%{
        github_id: "regular_gh_#{id}",
        login: "regular_user_#{id}",
        name: "Regular User #{id}",
        email: "regular_#{id}@example.com",
        avatar_url: "https://example.com/avatar_regular_#{id}.png",
        admin: false
      })

    {:ok, %Project{} = app} =
      Projects.create_project(Scope.for_user(admin), %{
        name: "Settings App",
        github_repo: "example/settings-app-#{id}",
        github_installation_id: 333,
        key: "SAP#{id}",
        default_branch: "main",
        ci_command: "mix test",
        ci_reserved_cpus: 3
      })

    %{admin_conn: log_in_user(conn, admin), admin: admin, regular_conn: log_in_user(conn, regular), app: app}
  end

  describe "who opens it" do
    test "someone signed out is sent to sign in", %{conn: conn, app: app} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/settings/projects/#{app.id}")
    end

    test "someone who is not an admin is turned away and sees none of its variables", %{
      regular_conn: conn,
      app: app
    } do
      app |> Project.env_file_changeset("SECRET=hidden\n") |> Repo.update!()

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/settings/projects/#{app.id}")
      assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/settings/projects/new")
    end

    test "an address whose project does not exist goes back to the list", %{admin_conn: conn} do
      assert {:error, {:live_redirect, %{to: "/settings/projects"}}} =
               live(conn, ~p"/settings/projects/prj_000000000000000000000000")
    end
  end

  test "shows every setting in its own card, with the project's name and Save and Discard at the top", %{
    admin_conn: conn,
    app: app
  } do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

    assert page_title(view) =~ "Settings App"
    assert has_element?(view, "#project-header #project-title", "Settings App")
    assert has_element?(view, "#project-header", "Active")
    assert has_element?(view, "#project-header", "CI: 3 CPUs")
    assert has_element?(view, "#back-to-projects[href='/settings/projects']")
    assert has_element?(view, "#save-project-button[disabled]", "Save")
    assert has_element?(view, "#discard-project-button[disabled]", "Discard")

    for {key, title} <- [
          general: "General",
          env: ".env",
          sandbox: "Sandbox",
          platforms: "Platforms",
          ci: "CI and review",
          triage: "Triage",
          alerts: "Slack alerts"
        ] do
      assert has_element?(view, "#project-section-index a#index-#{key}[href='##{key}']", title)
      assert has_element?(view, "section##{key} h3", title)
    end

    for input <- ["name", "github-repo", "installation-id", "default-branch", "key", "active"] do
      assert has_element?(view, "#general #project-#{input}-input[form=project-form]")
    end

    for input <- ["setup-script", "sandbox-image", "account-seed-command"] do
      assert has_element?(view, "#sandbox #project-#{input}-input[form=project-form]")
    end

    assert has_element?(view, "#platforms #project-platform-paths-input[form=project-form]")
    assert has_element?(view, "#platforms #project-ios-ci-command-input[form=project-form]")
    assert has_element?(view, "#platforms #project-android-env-input[form=project-form]")

    for input <- ["ci-command", "ci-timeout", "ci-cpus", "ci-memory", "qa-skip-paths"] do
      assert has_element?(view, "#ci #project-#{input}-input[form=project-form]")
    end

    assert has_element?(view, "#triage #project-triage-user-input[form=project-form]")
    assert has_element?(view, "#triage #slack-channels-form")
    assert has_element?(view, "#env #env-file-form")
    assert has_element?(view, "#alerts #learnings-channel-picker")
    assert has_element?(view, "#project-key-hint", "Names its issues, as in KEY-12. Fixed once the project has issues.")
    assert has_element?(view, "#ci", "Leave it empty to skip CI.")
    refute has_element?(view, "[id^=index-][id$=-unsaved]")
  end

  test "a change marks its section, and Platforms stays unmarked", %{
    admin_conn: conn,
    admin: admin,
    app: app
  } do
    {:ok, ios_only} =
      Projects.update_project(Scope.for_user(admin), app, %{
        "platform_settings" => %{"0" => %{"platform" => "ios", "ci_command" => "bin/ios-ci"}}
      })

    {:ok, none} =
      Projects.create_project(Scope.for_user(admin), %{
        name: "No Platforms",
        github_repo: "example/no-platforms-#{System.unique_integer([:positive])}",
        github_installation_id: 334,
        key: "NOPLAT",
        default_branch: "main"
      })

    for project <- [ios_only, none] do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{project.id}")
      view |> form("#project-form", %{"project" => %{"ci_command" => "bin/strict-ci"}}) |> render_change()

      assert has_element?(view, "#index-ci-unsaved", "Unsaved")
      refute has_element?(view, "#index-platforms-unsaved")
      refute has_element?(view, "#index-general-unsaved")
      assert has_element?(view, "#project-status-unsaved", "Unsaved changes")
      refute has_element?(view, "#project-status-unsaved", "Unsaved changes in")
      refute has_element?(view, "#save-project-button[disabled]")
      refute has_element?(view, "#discard-project-button[disabled]")
    end
  end

  test "one Save saves the fields, the .env rows and the Slack channels, and says so", %{
    admin_conn: conn,
    app: app
  } do
    %{workspace: workspace, channel: channel} = connect_slack_channel(app)
    posthog = "C#{System.unique_integer([:positive])}ph"

    stub_slack(
      team_id: workspace.external_id,
      channels: [{channel.external_id, "rail-feedback"}, {posthog, "posthog-index"}]
    )

    app |> Project.env_file_changeset("FOO=1\n") |> Repo.update!()

    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

    view |> form("#project-form", %{"project" => %{"ci_command" => "mise run ci"}}) |> render_change()
    view |> form("#env-file-form") |> render_change(%{"env_file" => %{"variables_sort" => ["0", "new"]}})

    view
    |> form("#env-file-form", %{"env_file" => %{"variables" => %{"1" => %{"name" => "NEW", "value" => "2"}}}})
    |> render_change()

    view
    |> form("#slack-channels-form", %{
      "channels" => %{channel.external_id => %{"included" => "true"}, posthog => %{"included" => "true"}}
    })
    |> render_change()

    assert has_element?(view, "#project-status-unsaved", "Unsaved changes")
    assert has_element?(view, "#index-env-unsaved")
    assert has_element?(view, "#index-ci-unsaved")
    assert has_element?(view, "#index-triage-unsaved")

    view |> element("#save-project-button") |> render_click()

    assert %Project{ci_command: "mise run ci", env_file: "FOO=1\nNEW=2\n"} = Repo.reload!(app)

    assert [%{external_id: ^posthog, name: "posthog-index"}, %{external_id: _feedback}] =
             Projects.list_slack_channels(app)

    assert has_element?(view, "#project-saved", "Saved")
    assert has_element?(view, "#env-file-saved", "Saved")
    assert has_element?(view, "#save-project-button[disabled]")
    assert has_element?(view, "#discard-project-button[disabled]")
    refute has_element?(view, "[id^=index-][id$=-unsaved]")
    assert has_element?(view, "input[aria-label=Name][value=NEW]")
  end

  test "Discard puts the fields, the .env rows and the Slack channels back and writes nothing", %{
    admin_conn: conn,
    app: app
  } do
    %{workspace: workspace, channel: channel} = connect_slack_channel(app)
    posthog = "C#{System.unique_integer([:positive])}ph"

    stub_slack(
      team_id: workspace.external_id,
      channels: [{channel.external_id, "rail-feedback"}, {posthog, "posthog-index"}]
    )

    app |> Project.env_file_changeset("FOO=1\n") |> Repo.update!()

    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

    view |> form("#project-form", %{"project" => %{"ci_command" => "mise run ci"}}) |> render_change()
    view |> form("#env-file-form") |> render_change(%{"env_file" => %{"variables_drop" => ["0"]}})
    view |> form("#slack-channels-form", %{"channels" => %{posthog => %{"included" => "true"}}}) |> render_change()

    view |> element("#discard-project-button") |> render_click()

    assert has_element?(view, "#project-ci-command-input[value='mix test']")
    assert has_element?(view, "input[aria-label=Name][value=FOO]")
    refute has_element?(view, "#slack-channel-#{posthog}[checked]")
    assert has_element?(view, "#slack-channel-#{channel.external_id}[checked]")
    assert has_element?(view, "#save-project-button[disabled]")
    refute has_element?(view, "#project-status-unsaved")
    assert %Project{ci_command: "mix test", env_file: "FOO=1\n"} = Repo.reload!(app)
    assert [%{external_id: _feedback}] = Projects.list_slack_channels(app)
  end

  test "a field error and a .env error show beside each after one Save, and nothing is saved", %{
    admin_conn: conn,
    app: app
  } do
    app |> Project.env_file_changeset("FOO=1\nBAR=2\n") |> Repo.update!()
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

    view |> form("#project-form", %{"project" => %{"name" => "", "ci_command" => "mise run ci"}}) |> render_change()

    view
    |> form("#env-file-form", %{"env_file" => %{"variables" => %{"0" => %{"name" => "FOO"}, "1" => %{"name" => "FOO"}}}})
    |> render_change()

    view |> element("#save-project-button") |> render_click()

    assert has_element?(view, "#project-name-error", "can't be blank")
    assert has_element?(view, "[id^=env-name-error-]", "FOO is already set above")
    assert has_element?(view, "#index-general-error", "Error")
    assert has_element?(view, "#index-env-error", "Error")
    assert has_element?(view, "#index-ci-unsaved")
    assert has_element?(view, "#project-status-error", "Nothing was saved. Fix the fields marked in General and .env.")
    assert %Project{name: "Settings App", ci_command: "mix test", env_file: "FOO=1\nBAR=2\n"} = Repo.reload!(app)

    view |> form("#project-form", %{"project" => %{"name" => "Fixed"}}) |> render_change()
    refute has_element?(view, "#project-status-error")
    assert has_element?(view, "#index-general-unsaved")
    assert has_element?(view, "#index-env-error")
    assert has_element?(view, "#project-status-unsaved", "Unsaved changes")
  end

  test "clearing a required field is an unsaved change that Save refuses beside it", %{admin_conn: conn, app: app} do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
    view |> form("#project-form", %{"project" => %{"name" => "", "ci_reserved_cpus" => ""}}) |> render_change()

    assert has_element?(view, "#project-status-unsaved", "Unsaved changes")
    assert has_element?(view, "#index-general-unsaved")
    assert has_element?(view, "#index-ci-unsaved")
    refute has_element?(view, "#project-ci-cpus-input[value='3']")
    refute has_element?(view, "#save-project-button[disabled]")

    view |> element("#save-project-button") |> render_click()

    assert has_element?(view, "#project-status-error", "Nothing was saved. Fix the field marked in General.")
    assert has_element?(view, "#project-name-error", "can't be blank")
    refute has_element?(view, "#project-name-input[value='Settings App']")
    assert %Project{name: "Settings App"} = Repo.reload!(app)

    view |> element("#discard-project-button") |> render_click()
    assert has_element?(view, "#project-name-input[value='Settings App']")
    refute has_element?(view, "#project-name-error")
  end

  test "a .env row error alone names the row at the top", %{admin_conn: conn, app: app} do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
    view |> form("#env-file-form") |> render_change(%{"env_file" => %{"variables_sort" => ["new"]}})
    view |> element("#save-project-button") |> render_click()

    assert has_element?(view, "#project-status-error", "Nothing was saved. Fix the row marked in .env.")
    assert has_element?(view, "[id^=env-name-error-]", "can't be blank")
  end

  test "a second Save with nothing unsaved saves nothing", %{admin_conn: conn, app: app} do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
    Phoenix.PubSub.subscribe(Rail.PubSub, "projects")

    render_click(view, "save", %{})

    refute_received {:project_changed, _id}
    refute has_element?(view, "#project-saved")
  end

  test "a Key another project uses stays refused when the project is saved elsewhere, until it no longer is", %{
    admin_conn: conn,
    admin: admin,
    app: app
  } do
    {:ok, other} =
      Projects.create_project(Scope.for_user(admin), %{
        name: "Other",
        github_repo: "example/other-#{System.unique_integer([:positive])}",
        github_installation_id: 9,
        key: "OTHKEY#{System.unique_integer([:positive])}",
        default_branch: "main"
      })

    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
    view |> form("#project-form", %{"project" => %{"key" => other.key}}) |> render_change()
    view |> element("#save-project-button") |> render_click()
    assert has_element?(view, "#project-key-error", "has already been taken")

    {:ok, app} = Projects.update_project(system_scope(), app, %{"ci_command" => "mise run ci"})

    assert has_element?(view, "#project-key-error", "has already been taken")
    assert has_element?(view, "#index-general-error")
    assert has_element?(view, "#project-status-error", "Nothing was saved. Fix the field marked in General.")

    {:ok, _other} =
      Projects.update_project(system_scope(), other, %{"key" => "FREED#{System.unique_integer([:positive])}"})

    {:ok, _app} = Projects.update_project(system_scope(), app, %{"key" => other.key})

    refute has_element?(view, "#project-key-error")
    refute has_element?(view, "#index-general-error")
    refute has_element?(view, "#project-status-error")
  end

  test "a refused Key stays beside it while the admin types elsewhere, and goes once the Key changes", %{
    admin_conn: conn,
    admin: admin,
    app: app
  } do
    {:ok, other} =
      Projects.create_project(Scope.for_user(admin), %{
        name: "Other",
        github_repo: "example/other-#{System.unique_integer([:positive])}",
        github_installation_id: 9,
        key: "OTHKEY#{System.unique_integer([:positive])}",
        default_branch: "main"
      })

    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
    view |> form("#project-form", %{"project" => %{"key" => other.key}}) |> render_change()
    view |> element("#save-project-button") |> render_click()
    assert has_element?(view, "#project-key-error", "has already been taken")

    view |> form("#project-form", %{"project" => %{"ci_command" => "mise run ci --seed 7"}}) |> render_change()

    assert has_element?(view, "#project-key-error", "has already been taken")
    assert has_element?(view, "#index-general-unsaved")
    assert has_element?(view, "#project-status-unsaved", "Unsaved changes")

    view |> form("#project-form", %{"project" => %{"ci_command" => "mise run ci --seed 8"}}) |> render_change()
    assert has_element?(view, "#project-key-error", "has already been taken")

    view |> form("#project-form", %{"project" => %{"key" => "FREEKEY"}}) |> render_change()
    refute has_element?(view, "#project-key-error")
  end

  test "a project with issues keeps its key, and says so", %{admin_conn: conn, github_project: project} do
    github_issue(project)

    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{project.id}")
    view |> form("#project-form", %{"project" => %{"key" => "TGH2"}}) |> render_change()
    view |> element("#save-project-button") |> render_click()

    assert has_element?(view, "#project-key-error", "cannot change once the project has issues")
    assert has_element?(view, "#index-general-error")
    assert %Project{key: "tgh"} = Repo.get!(Project, project.id)
  end

  test "sets the script a project's new checkouts are set up with, and each platform's settings", %{
    admin_conn: conn,
    app: app
  } do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

    view |> form("#project-form", %{"project" => %{"setup_script" => "/etc/setup"}}) |> render_change()
    view |> element("#save-project-button") |> render_click()
    assert has_element?(view, "label[for=project-setup-script-input]", "Setup Script")
    assert has_element?(view, "#project-setup-script-error", "must be a path inside the repository")
    assert has_element?(view, "#index-sandbox-error")

    view
    |> form("#project-form", %{
      "project" => %{
        "setup_script" => "scripts/setup.sh",
        "ci_reserved_memory_gb" => "4",
        "platform_paths" => "mobile/ios/** ios\nmobile/android/** -> android",
        "platform_settings" => %{
          "0" => %{
            "platform" => "ios",
            "toolchain_command" => "bin/setup --ci",
            "ci_command" => "bin/ios-ci",
            "env" => "DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer"
          },
          "1" => %{"platform" => "android", "ci_command" => "bin/android-ci"}
        }
      }
    })
    |> render_change()

    assert has_element?(view, "#index-platforms-unsaved")
    view |> element("#save-project-button") |> render_click()

    assert %Project{
             setup_script: "scripts/setup.sh",
             ci_reserved_memory_gb: 4,
             platform_paths: [%{glob: "mobile/ios/**", platform: :ios}, %{glob: "mobile/android/**", platform: :android}],
             platform_settings: [
               %{
                 platform: :ios,
                 toolchain_command: "bin/setup --ci",
                 env: %{"DEVELOPER_DIR" => "/Applications/Xcode.app/Contents/Developer"}
               },
               %{platform: :android, ci_command: "bin/android-ci"}
             ]
           } = Repo.get!(Project, app.id)

    refute has_element?(view, "#index-platforms-unsaved")
    assert has_element?(view, "#project-platform-paths-input", "mobile/ios/** ios")
    assert has_element?(view, "#project-ios-env-input", "DEVELOPER_DIR=")

    html =
      view
      |> form("#project-form", %{
        "project" => %{
          "platform_paths" => "nowhere",
          "platform_settings" => %{"0" => %{"platform" => "ios", "ci_timeout_minutes" => "0", "env" => "not a variable"}}
        }
      })
      |> render_change()

    assert html =~ "Each line needs a glob"
    assert html =~ "Ci timeout minutes must be at least a minute"
    refute has_element?(view, "#project-ios-cpus-input")
    refute has_element?(view, "#project-ios-memory-input")
    assert html =~ "each line is NAME=value"
  end

  test "sets the image a project's sandboxes run, and refuses one that is no image reference", %{
    admin_conn: conn,
    app: app
  } do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

    assert has_element?(view, "#project-sandbox-image-input[placeholder='ghcr.io/dish-books/rail-sandbox:main']")
    assert has_element?(view, "#sandbox", "Nothing runs for the project without one.")

    view |> form("#project-form", %{"project" => %{"sandbox_image" => "Not An Image!"}}) |> render_change()
    assert view |> element("#save-project-button") |> render_click() =~ "must be an image reference"

    image = "us-docker.pkg.dev/dishbooks/rail/app:main"
    view |> form("#project-form", %{"project" => %{"sandbox_image" => image}}) |> render_change()
    view |> element("#save-project-button") |> render_click()

    assert %Project{sandbox_image: ^image} = Repo.get!(Project, app.id)
  end

  test "refuses web's memory reservation below a gigabyte", %{admin_conn: conn, app: app} do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
    view |> form("#project-form", %{"project" => %{"ci_reserved_memory_gb" => "0"}}) |> render_change()

    assert has_element?(view, "#project-ci-memory-error", "must be at least 1 GB")
  end

  test "sets the command a project's CI runs, how long it may take and the CPUs it asks for", %{
    admin_conn: conn,
    app: app
  } do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

    assert has_element?(view, "#project-ci-cpus-input[value='3']")

    assert has_element?(
             view,
             "#project-ci-cpus-help",
             "Each CI run's pod asks Kubernetes for this many and runs its suite on them. A change applies from the next CI run."
           )

    view
    |> form("#project-form", %{"project" => %{"ci_command" => "mise run ci", "ci_timeout_minutes" => "0"}})
    |> render_change()

    assert view |> element("#save-project-button") |> render_click() =~ "must be at least a minute"

    view
    |> form("#project-form", %{"project" => %{"ci_timeout_minutes" => "45", "ci_reserved_cpus" => "0"}})
    |> render_change()

    view |> element("#save-project-button") |> render_click()

    assert has_element?(view, "#project-ci-cpus-input[aria-invalid='true']")
    assert has_element?(view, "#project-ci-cpus-error", "must be at least 1 CPU")
    assert %Project{ci_reserved_cpus: 3, ci_command: "mix test"} = Repo.get!(Project, app.id)

    view |> form("#project-form", %{"project" => %{"ci_reserved_cpus" => "2"}}) |> render_change()
    view |> element("#save-project-button") |> render_click()

    assert %Project{ci_command: "mise run ci", ci_timeout_minutes: 45, ci_reserved_cpus: 2} = Repo.get!(Project, app.id)
    assert has_element?(view, "#project-header", "CI: 2 CPUs")
  end

  test "sets the seed that signs each agent's browser in as a fresh account, and clears it", %{
    admin_conn: conn,
    app: app
  } do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

    view
    |> form("#project-form", %{"project" => %{"account_seed_command" => "mix run scripts/seed_account.exs"}})
    |> render_change()

    view |> element("#save-project-button") |> render_click()

    assert %Project{account_seed_command: "mix run scripts/seed_account.exs"} = Repo.get!(Project, app.id)
    assert has_element?(view, "#project-account-seed-command-input[value='mix run scripts/seed_account.exs']")

    view |> form("#project-form", %{"project" => %{"account_seed_command" => ""}}) |> render_change()
    view |> element("#save-project-button") |> render_click()

    assert %Project{account_seed_command: nil} = Repo.get!(Project, app.id)
  end

  test "edits the files nobody sees one glob to a line, starting from tests and docs", %{admin_conn: conn, app: app} do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
    assert view |> element("#project-qa-skip-paths-input") |> render() =~ "**/*_test.exs\n**/test/**"

    view |> form("#project-form", %{"project" => %{"qa_skip_paths" => " spec/**\n\n**/*.md \n"}}) |> render_change()
    view |> element("#save-project-button") |> render_click()

    assert %Project{qa_skip_paths: ["spec/**", "**/*.md"]} = Repo.get!(Project, app.id)

    view |> form("#project-form", %{"project" => %{"qa_skip_paths" => ""}}) |> render_change()
    view |> element("#save-project-button") |> render_click()

    assert %Project{qa_skip_paths: []} = Repo.get!(Project, app.id)
  end

  test "turns a project inactive and renames it, and the header follows", %{admin_conn: conn, app: app} do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

    view
    |> form("#project-form", %{
      "project" => %{"name" => "Renamed App", "default_branch" => "develop", "active" => "false"}
    })
    |> render_change()

    assert has_element?(view, "#project-status-unsaved", "Unsaved changes")
    assert has_element?(view, "#index-general-unsaved")
    view |> element("#save-project-button") |> render_click()

    assert %Project{name: "Renamed App", default_branch: "develop", active: false} = Repo.get!(Project, app.id)
    assert has_element?(view, "#project-title", "Renamed App")
    assert has_element?(view, "#project-header", "Inactive")
  end

  test "names whose MCP connections triage uses", %{admin_conn: conn, admin: %{id: admin_id}, app: app} do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
    assert has_element?(view, "#project-triage-user-input option[value='#{admin_id}']")

    view |> form("#project-form", %{"project" => %{"triage_user_id" => admin_id}}) |> render_change()
    assert has_element?(view, "#index-triage-unsaved")
    view |> element("#save-project-button") |> render_click()

    assert %Project{triage_user_id: ^admin_id} = Repo.get!(Project, app.id)
  end

  test "a project with no Slack workspace to pick from says where to add one", %{admin_conn: conn, app: app} do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

    assert has_element?(view, "#slack-channels-empty", "Add a Slack workspace")

    view |> element("#learnings-channel-picker-trigger") |> render_click()
    assert has_element?(view, "#learnings-channel-picker-none")
    refute has_element?(view, "#learnings-channel-picker-options button[phx-value-channel_id]")
  end

  describe "New project" do
    test "shows the same cards, with the .env, Slack channels and Slack alerts waiting for the project", %{
      admin_conn: conn
    } do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/new")

      assert page_title(view) =~ "New project"
      assert has_element?(view, "#project-header h2", "New project")
      assert has_element?(view, "#project-header", "Slack channels and Slack alerts open once it exists.")
      assert has_element?(view, "#cancel-project-button[href='/settings/projects']", "Cancel")
      assert has_element?(view, "#save-project-button", "Create project")
      refute has_element?(view, "#discard-project-button")
      assert has_element?(view, "span#index-env[aria-disabled=true]", ".env")
      refute has_element?(view, "a#index-env")
      assert has_element?(view, "#env", "Create the project first.")
      refute has_element?(view, "#env-file-form")
      assert has_element?(view, "#slack-channels-later", "Slack channels open once the project exists.")
      assert has_element?(view, "#alerts", "Opens once the project exists.")
      refute has_element?(view, "#learnings-channel-picker")
      assert has_element?(view, "#project-default-branch-input[value=main]")
      assert has_element?(view, "#project-active-input[checked]")
      assert has_element?(view, "#project-key-input[placeholder='e.g. RAIL']")
      refute has_element?(view, "#project-name-error")
      refute has_element?(view, "#project-github-repo-error")
      refute has_element?(view, "#project-installation-id-error")
      refute has_element?(view, "#project-key-error")
    end

    test "Create project with an error shows it beside the field and on its section", %{admin_conn: conn} do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/new")

      view
      |> form("#project-form", %{"project" => %{"name" => "", "github_repo" => "", "default_branch" => ""}})
      |> render_change()

      assert has_element?(view, "#project-name-error", "can't be blank")
      assert has_element?(view, "#project-default-branch-error", "can't be blank")

      view |> element("#save-project-button") |> render_click()

      assert has_element?(view, "#project-github-repo-error", "can't be blank")
      assert has_element?(view, "#index-general-error")
      assert has_element?(view, "#project-status-error", "Nothing was saved. Fix the fields marked in General.")
    end

    test "Create project lands on the new project's page, where its .env can be edited", %{admin_conn: conn} do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/new")
      key = "Own#{System.unique_integer([:positive])}"
      repo = "example/#{key}"

      view
      |> form("#project-form", %{
        "project" => %{
          "name" => "Brand New Project",
          "github_repo" => repo,
          "github_installation_id" => "9988",
          "key" => key
        }
      })
      |> render_change()

      {:error, {:live_redirect, %{to: path}}} = view |> element("#save-project-button") |> render_click()

      assert %Project{id: project_id, key: ^key, default_branch: "main", active: true} =
               Repo.get_by!(Project, github_repo: repo)

      assert path == "/settings/projects/#{project_id}"
      assert {:ok, page, _html} = live(conn, path)
      assert has_element?(page, "#project-title", "Brand New Project")
      assert has_element?(page, "#env-file-empty", "No variables yet.")
    end
  end

  describe "triage channels" do
    setup %{app: app} do
      %{workspace: workspace, channel: channel} = connect_slack_channel(app)
      posthog = "C#{System.unique_integer([:positive])}ph"

      stub_slack(
        team_id: workspace.external_id,
        channels: [{channel.external_id, "rail-feedback"}, {posthog, "posthog-index"}]
      )

      %{channel: channel, posthog: posthog, workspace: workspace}
    end

    test "an admin picks the project's channels, which of them triage bot posts and which are external", %{
      admin_conn: conn,
      app: app,
      channel: channel,
      posthog: posthog
    } do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      assert has_element?(view, "#slack-channel-#{channel.external_id}[checked]")
      refute has_element?(view, "#slack-channel-#{posthog}[checked]")
      refute has_element?(view, "#slack-channel-bots-#{posthog}")
      assert has_element?(view, "label > #slack-channel-bots-#{channel.external_id}")
      assert has_element?(view, "label + label > #slack-channel-external-#{channel.external_id}")

      params = %{
        "channels" => %{
          channel.external_id => %{"included" => "false"},
          posthog => %{"included" => "true"}
        }
      }

      view |> form("#slack-channels-form", params) |> render_change()
      assert has_element?(view, "#slack-channel-bots-#{posthog}")

      params =
        put_in(params, ["channels", posthog], %{
          "included" => "true",
          "bot_triage_enabled" => "true",
          "external" => "true"
        })

      view |> form("#slack-channels-form", params) |> render_change()
      assert has_element?(view, "#slack-channels-form", "Triage bot messages is for channels where tools such as PostHog")
      assert has_element?(view, "#slack-channels-form", "Rail never posts an issue link there.")

      view |> element("#save-project-button") |> render_click()

      assert [%{id: posthog_row, external_id: ^posthog, name: "posthog-index", bot_triage_enabled: true, external: true}] =
               Projects.list_slack_channels(app)

      assert has_element?(view, "#slack-channel-external-#{posthog}[checked]")

      view
      |> form("#slack-channels-form", put_in(params, ["channels", posthog, "bot_triage_enabled"], "false"))
      |> render_change()

      view |> element("#save-project-button") |> render_click()

      assert [%{id: ^posthog_row, bot_triage_enabled: false}] = Projects.list_slack_channels(app)
    end

    test "a stored channel Slack no longer lists stays checked and survives a save, with its threads", %{
      admin_conn: conn,
      app: app,
      channel: %{id: channel_id} = channel,
      workspace: workspace,
      posthog: posthog
    } do
      {:ok, %{id: thread_id}} = Rail.Triage.handle_slack_event(workspace, slack_message_event(channel, %{}))
      stub_slack(team_id: workspace.external_id, channels: [{posthog, "posthog-index"}])

      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      assert has_element?(view, "#slack-channel-#{channel.external_id}[checked]")
      assert has_element?(view, "#slack-channel-unlisted-#{channel.external_id}", "Not listed by Slack")

      view
      |> form("#slack-channels-form", %{
        "channels" => %{posthog => %{"included" => "true"}, channel.external_id => %{"included" => "true"}}
      })
      |> render_change()

      view |> element("#save-project-button") |> render_click()

      assert [%{external_id: ^posthog}, %{id: ^channel_id, name: "rail-feedback"}] = Projects.list_slack_channels(app)
      assert {:ok, %{id: ^thread_id}} = Rail.Triage.get_triage_thread(system_scope(), thread_id)
    end

    test "Save with a channel unchecked that has triage threads asks first, and saves nothing until answered", %{
      admin_conn: conn,
      app: app,
      channel: %{id: channel_id} = channel,
      workspace: workspace,
      posthog: posthog
    } do
      {:ok, %{id: thread_id}} = Rail.Triage.handle_slack_event(workspace, slack_message_event(channel, %{}))
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      view |> form("#project-form", %{"project" => %{"ci_command" => "mise run ci"}}) |> render_change()

      view
      |> form("#slack-channels-form", %{
        "channels" => %{channel.external_id => %{"included" => "false"}, posthog => %{"included" => "true"}}
      })
      |> render_change()

      view |> element("#save-project-button") |> render_click()

      assert has_element?(view, "#remove-channels-modal[role=dialog]")
      assert has_element?(view, "#remove-channels-title", "Remove #rail-feedback?")
      assert has_element?(view, "#remove-channels-modal", "Removing #rail-feedback deletes 1 triage thread,")
      assert has_element?(view, "#remove-channels-modal", "Nothing on this page is saved until you choose.")
      assert [%{id: ^channel_id}] = Projects.list_slack_channels(app)
      assert %Project{ci_command: "mix test"} = Repo.reload!(app)

      view |> element("#cancel-remove-channels-button") |> render_click()
      refute has_element?(view, "#remove-channels-modal")
      assert [%{id: ^channel_id}] = Projects.list_slack_channels(app)
      assert has_element?(view, "#project-status-unsaved")

      view |> element("#save-project-button") |> render_click()
      view |> element("#confirm-remove-channels-button") |> render_click()

      refute has_element?(view, "#remove-channels-modal")
      assert has_element?(view, "#project-saved")
      assert [%{external_id: ^posthog}] = Projects.list_slack_channels(app)
      assert %Project{ci_command: "mise run ci"} = Repo.reload!(app)
      assert {:error, :not_found} = Rail.Triage.get_triage_thread(system_scope(), thread_id)
    end

    test "unchecking two channels with threads names both before anything is saved", %{
      admin_conn: conn,
      app: app,
      channel: channel,
      workspace: workspace,
      posthog: posthog
    } do
      {:ok, _app} =
        Projects.update_project(system_scope(), app, %{
          "slack_channels" => [
            %{
              "id" => channel.id,
              "external_id" => channel.external_id,
              "name" => "rail-feedback",
              "slack_workspace_id" => workspace.id
            },
            %{"external_id" => posthog, "name" => "posthog-index", "slack_workspace_id" => workspace.id}
          ]
        })

      {:ok, posthog_channel} = Projects.get_slack_channel(external_id: posthog)
      {:ok, _thread} = Rail.Triage.handle_slack_event(workspace, slack_message_event(channel, %{}))
      {:ok, _thread} = Rail.Triage.handle_slack_event(workspace, slack_message_event(posthog_channel, %{}))

      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      view
      |> form("#slack-channels-form", %{
        "channels" => %{channel.external_id => %{"included" => "false"}, posthog => %{"included" => "false"}}
      })
      |> render_change()

      view |> element("#save-project-button") |> render_click()

      assert has_element?(view, "#remove-channels-title", "Remove these channels?")
      assert has_element?(view, "#remove-channels-modal", "Removing #rail-feedback deletes 1 triage thread,")
      assert has_element?(view, "#remove-channels-modal", "Removing #posthog-index deletes 1 triage thread,")
      assert [_posthog, _feedback] = Projects.list_slack_channels(app)

      render_keydown(element(view, "#remove-channels-overlay"), %{"key" => "Escape"})
      refute has_element?(view, "#remove-channels-modal")
    end

    test "a channel saved elsewhere that Slack does not list shows checked and marked so", %{
      admin_conn: conn,
      app: app,
      channel: channel,
      workspace: workspace
    } do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      {:ok, _app} =
        Projects.update_project(system_scope(), app, %{
          "slack_channels" => [
            %{
              "id" => channel.id,
              "external_id" => channel.external_id,
              "name" => "rail-feedback",
              "slack_workspace_id" => workspace.id
            },
            %{"external_id" => "C_ARCHIVED", "name" => "old-incidents", "slack_workspace_id" => workspace.id}
          ]
        })

      assert has_element?(view, "#slack-channel-C_ARCHIVED[checked]")
      assert has_element?(view, "#slack-channel-unlisted-C_ARCHIVED", "Not listed by Slack")
      assert has_element?(view, "#save-project-button[disabled]")
    end

    test "a channel another project holds is refused beside the channels, and nothing is saved", %{
      admin_conn: conn,
      admin: admin,
      app: app,
      posthog: posthog,
      workspace: workspace
    } do
      {:ok, other} =
        Projects.create_project(Scope.for_user(admin), %{
          name: "Other",
          github_repo: "example/other-#{System.unique_integer([:positive])}",
          github_installation_id: 9,
          key: "OTHPRJ",
          default_branch: "main"
        })

      held = %{"external_id" => posthog, "name" => "posthog-index", "slack_workspace_id" => workspace.id}
      {:ok, _held} = Projects.update_project(Scope.for_user(admin), other, %{"slack_channels" => [held]})

      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
      view |> form("#project-form", %{"project" => %{"ci_command" => "mise run ci"}}) |> render_change()
      view |> form("#slack-channels-form", %{"channels" => %{posthog => %{"included" => "true"}}}) |> render_change()
      view |> element("#save-project-button") |> render_click()

      assert has_element?(view, "#slack-channels-error", "is connected to another project")
      assert has_element?(view, "#index-triage-error")
      assert %Project{ci_command: "mix test"} = Repo.reload!(app)

      {:ok, _app} = Projects.update_project(Scope.for_user(admin), app, %{"name" => "Renamed elsewhere"})

      assert has_element?(view, "#project-title", "Renamed elsewhere")
      assert has_element?(view, "#slack-channels-error", "is connected to another project")
      assert has_element?(view, "#index-triage-error")
      assert has_element?(view, "#project-status-error", "Fix the field marked in Triage.")
    end

    test "a Slack that cannot list its channels offers only what the project already has", %{
      admin_conn: conn,
      app: app,
      channel: channel,
      posthog: posthog
    } do
      Req.Test.stub(Rail.Slack, &Req.Test.json(&1, %{"ok" => false, "error" => "ratelimited"}))

      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      assert has_element?(view, "#slack-channel-unlisted-#{channel.external_id}", "Not listed by Slack")
      refute has_element?(view, "#slack-channel-#{posthog}")

      view |> element("#learnings-channel-picker-trigger") |> render_click()
      assert has_element?(view, "#learnings-channel-picker-none")
      refute has_element?(view, "#learnings-channel-picker-options", "Acme")
    end

    test "the Slack alerts picker saves the moment a channel is picked, and Don't post clears it", %{
      admin_conn: conn,
      app: app,
      channel: %{id: channel_id},
      posthog: posthog,
      workspace: %{id: workspace_id}
    } do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
      assert has_element?(view, "#alerts #learnings-channel-picker-trigger", "Don't post")

      view |> element("#learnings-channel-picker-trigger") |> render_click()
      view |> element("#learnings-channel-picker-channel-#{posthog}") |> render_click()

      assert {:ok, %Project{learnings_slack_workspace_id: ^workspace_id, learnings_channel_external_id: ^posthog}} =
               Projects.get_project(app.id)

      assert has_element?(view, "#learnings-channel-picker-saved", "Saved")
      assert has_element?(view, "#learnings-channel-picker-trigger", "#posthog-index")
      refute has_element?(view, "#slack-channel-#{posthog}[checked]")
      assert has_element?(view, "#save-project-button[disabled]")
      assert [%{id: ^channel_id}] = Projects.list_slack_channels(app)

      view |> element("#learnings-channel-picker-trigger") |> render_click()
      view |> element("#learnings-channel-picker-none") |> render_click()

      assert {:ok, %Project{learnings_channel_external_id: nil}} = Projects.get_project(app.id)
      assert has_element?(view, "#learnings-channel-picker-trigger", "Don't post")
    end

    test "the Slack alerts picker shows Don't post, or the channel Slack names now and its workspace", %{
      admin_conn: conn,
      app: app,
      posthog: posthog,
      workspace: workspace
    } do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      assert has_element?(view, "#learnings-channel-picker", "Where Rail says a backend lost its sign-in.")
      assert has_element?(view, "#learnings-channel-picker-trigger", "Don't post")
      refute has_element?(view, "#learnings-channel-picker-saved")

      {:ok, app} =
        Projects.update_project(system_scope(), app, %{
          "learnings_slack_workspace_id" => workspace.id,
          "learnings_channel_external_id" => posthog
        })

      assert has_element?(view, "#learnings-channel-picker-trigger", "#posthog-index")
      assert has_element?(view, "#learnings-channel-picker-trigger", "Acme")

      {:ok, _app} =
        Projects.update_project(system_scope(), app, %{
          "learnings_slack_workspace_id" => workspace.id,
          "learnings_channel_external_id" => "C_GONE"
        })

      assert has_element?(view, "#learnings-channel-picker-trigger", "#C_GONE")
    end

    test "the picker lists Don't post and each workspace's channels, and a search narrows them", %{
      admin_conn: conn,
      app: app,
      channel: channel,
      posthog: posthog
    } do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
      refute has_element?(view, "#learnings-channel-picker-options")

      view |> element("#learnings-channel-picker-trigger") |> render_click()
      assert has_element?(view, "#learnings-channel-picker-none", "Don't post")
      assert has_element?(view, "#learnings-channel-picker-options", "Acme")
      assert has_element?(view, "#learnings-channel-picker-channel-#{channel.external_id}", "#rail-feedback")
      assert has_element?(view, "#learnings-channel-picker-channel-#{posthog}", "#posthog-index")

      view |> form("#learnings-channel-picker-search-form", %{"q" => " PostHog "}) |> render_change()
      assert has_element?(view, "#learnings-channel-picker-channel-#{posthog}")
      refute has_element?(view, "#learnings-channel-picker-channel-#{channel.external_id}")
      assert has_element?(view, "#learnings-channel-picker-none")

      view |> form("#learnings-channel-picker-search-form", %{"q" => "nothing like it"}) |> render_change()
      refute has_element?(view, "#learnings-channel-picker-options", "Acme")

      assert has_element?(view, "#learnings-channel-picker-options[phx-key=Escape]")
      render_keydown(element(view, "#learnings-channel-picker-options"), %{"key" => "Escape"})
      refute has_element?(view, "#learnings-channel-picker-options")

      view |> element("#learnings-channel-picker-trigger") |> render_click()
      assert has_element?(view, "#learnings-channel-picker-channel-#{channel.external_id}")

      view |> element("#learnings-channel-picker-trigger") |> render_click()
      refute has_element?(view, "#learnings-channel-picker-options")
    end

    test "the picker never offers a channel triage marked as shared outside the team", %{
      admin_conn: conn,
      app: app,
      channel: channel,
      posthog: posthog,
      workspace: workspace
    } do
      {:ok, _app} =
        Projects.update_project(system_scope(), app, %{
          "slack_channels" => [
            %{
              "id" => channel.id,
              "external_id" => channel.external_id,
              "name" => channel.name,
              "slack_workspace_id" => workspace.id
            },
            %{
              "external_id" => posthog,
              "name" => "posthog-index",
              "slack_workspace_id" => workspace.id,
              "external" => "true"
            }
          ]
        })

      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
      view |> element("#learnings-channel-picker-trigger") |> render_click()

      assert has_element?(view, "#learnings-channel-picker-channel-#{channel.external_id}", "#rail-feedback")
      refute has_element?(view, "#learnings-channel-picker-channel-#{posthog}")

      render_click(element(view, "#learnings-channel-picker-none"), %{
        "workspace_id" => workspace.id,
        "channel_id" => posthog
      })

      assert {:ok, %Project{learnings_channel_external_id: nil}} = Projects.get_project(app.id)
    end

    test "a channel the picker did not list is never saved", %{admin_conn: conn, app: app, workspace: workspace} do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
      view |> element("#learnings-channel-picker-trigger") |> render_click()

      render_click(element(view, "#learnings-channel-picker-none"), %{
        "workspace_id" => workspace.id,
        "channel_id" => "C_SMUGGLED"
      })

      assert {:ok, %Project{learnings_channel_external_id: nil}} = Projects.get_project(app.id)
      refute has_element?(view, "#learnings-channel-picker-saved")
    end

    test "unchecking a triage channel that is also the Slack alerts channel keeps the alerts channel", %{
      admin_conn: conn,
      app: app,
      channel: %{external_id: channel_id},
      posthog: posthog,
      workspace: %{id: workspace_id}
    } do
      {:ok, _app} =
        Projects.update_project(system_scope(), app, %{
          "learnings_slack_workspace_id" => workspace_id,
          "learnings_channel_external_id" => channel_id
        })

      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      view
      |> form("#slack-channels-form", %{
        "channels" => %{channel_id => %{"included" => "false"}, posthog => %{"included" => "true"}}
      })
      |> render_change()

      view |> element("#save-project-button") |> render_click()

      assert has_element?(view, "#project-saved")
      assert [%{external_id: ^posthog}] = Projects.list_slack_channels(app)

      assert {:ok, %Project{learnings_slack_workspace_id: ^workspace_id, learnings_channel_external_id: ^channel_id}} =
               Projects.get_project(app.id)

      assert has_element?(view, "#learnings-channel-picker-trigger", "#rail-feedback")
    end

    test "a save elsewhere shows here, and the admin's unsaved change stays", %{
      admin_conn: conn,
      app: app,
      channel: channel,
      posthog: posthog,
      workspace: workspace
    } do
      app |> Project.env_file_changeset("FOO=1\n") |> Repo.update!()
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      view |> form("#project-form", %{"project" => %{"ci_command" => "mise run ci"}}) |> render_change()

      {:ok, app} =
        Projects.update_project(system_scope(), app, %{
          "name" => "Renamed elsewhere",
          "learnings_slack_workspace_id" => workspace.id,
          "learnings_channel_external_id" => posthog,
          "slack_channels" => [
            %{
              "id" => channel.id,
              "external_id" => channel.external_id,
              "name" => "rail-feedback",
              "slack_workspace_id" => workspace.id
            },
            %{"external_id" => posthog, "name" => "posthog-index", "slack_workspace_id" => workspace.id}
          ]
        })

      {:ok, _written} =
        Projects.save_env_file(system_scope(), app, %{"variables" => %{"0" => %{"name" => "LATER", "value" => "2"}}})

      assert has_element?(view, "#project-title", "Renamed elsewhere")
      assert has_element?(view, "#project-name-input[value='Renamed elsewhere']")
      assert has_element?(view, "#learnings-channel-picker-trigger", "#posthog-index")
      assert has_element?(view, "#slack-channel-#{posthog}[checked]")
      assert has_element?(view, "input[aria-label=Name][value=LATER]")
      refute has_element?(view, "input[aria-label=Name][value=FOO]")
      assert has_element?(view, "#project-ci-command-input[value='mise run ci']")
      assert has_element?(view, "#project-status-unsaved", "Unsaved changes")
      assert has_element?(view, "#index-ci-unsaved")
      refute has_element?(view, "#index-triage-unsaved")

      send(view.pid, {:project_changed, "prj_000000000000000000000000"})
      send(view.pid, {:pipeline_event, "for another page"})
      assert has_element?(view, "#project-title", "Renamed elsewhere")
      assert has_element?(view, "#project-ci-command-input[value='mise run ci']")
    end

    test "unsaved channel picks survive a channel saved elsewhere, which joins them", %{
      admin_conn: conn,
      app: app,
      channel: channel,
      posthog: posthog,
      workspace: workspace
    } do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      view
      |> form("#slack-channels-form", %{
        "channels" => %{channel.external_id => %{"included" => "true", "external" => "true"}}
      })
      |> render_change()

      {:ok, _app} =
        Projects.update_project(system_scope(), app, %{
          "slack_channels" => [
            %{
              "id" => channel.id,
              "external_id" => channel.external_id,
              "name" => "rail-feedback",
              "slack_workspace_id" => workspace.id
            },
            %{"external_id" => posthog, "name" => "posthog-index", "slack_workspace_id" => workspace.id}
          ]
        })

      assert has_element?(view, "#slack-channel-#{posthog}[checked]")
      assert has_element?(view, "#slack-channel-external-#{channel.external_id}[checked]")
      assert has_element?(view, "#index-triage-unsaved")

      view |> element("#save-project-button") |> render_click()

      assert [%{external_id: ^posthog}, %{external: true}] = Projects.list_slack_channels(app)
    end

    test "a change to another project leaves the page as it is", %{admin_conn: conn, admin: admin, app: app} do
      {:ok, other} =
        Projects.create_project(Scope.for_user(admin), %{
          name: "Other",
          github_repo: "example/other-#{System.unique_integer([:positive])}",
          github_installation_id: 9,
          key: "OTHER2",
          default_branch: "main"
        })

      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")
      view |> form("#project-form", %{"project" => %{"ci_command" => "mise run ci"}}) |> render_change()

      {:ok, _other} = Projects.update_project(system_scope(), other, %{"name" => "Other renamed"})

      assert has_element?(view, "#project-title", "Settings App")
      assert has_element?(view, "#project-ci-command-input[value='mise run ci']")
      assert has_element?(view, "#project-status-unsaved")
    end
  end

  describe "the .env" do
    setup %{app: %{id: project_id} = app} do
      test = self()
      stub(Rail.Tools, :get_sandbox_file, fn _task, _path -> {:error, :missing} end)

      stub(Rail.Tools, :put_sandbox_files, fn task, files ->
        send(test, {:put_sandbox_files, task.checkout_path, files})
        :ok
      end)

      unique = System.unique_integer([:positive])

      checkouts =
        for number <- 1..2 do
          branch = "env-page-#{number}-#{unique}"
          path = Path.join(System.tmp_dir!(), "rail_env_page_#{unique}/checkouts/#{branch}")

          issue =
            Repo.insert!(
              Issue.changeset(%Issue{origin: :form}, %{
                project_id: project_id,
                identifier: branch,
                title: branch,
                state: :todo
              })
            )

          %Task{}
          |> Task.changeset(
            %{issue_id: issue.id, stage: :engineer, branch_name: branch, checkout_path: path, scratch_path: path},
            project_id
          )
          |> Repo.insert!()

          path
        end

      %{app: app, checkouts: checkouts}
    end

    test "shows each variable with its value hidden, and Save writes an added row to every checkout", %{
      admin_conn: conn,
      app: app,
      checkouts: checkouts
    } do
      app |> Project.env_file_changeset("# Secrets\nFOO=bar\nexport BAZ=\"q x\"\n") |> Repo.update!()
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      assert has_element?(view, "input[aria-label=Name][value=FOO]")
      assert has_element?(view, "input[type=password][aria-label='Value of FOO'][value=bar]")
      assert has_element?(view, "input[type=password][aria-label='Value of BAZ'][value='\"q x\"']")
      assert has_element?(view, "button[aria-label='Show value'][aria-pressed=false]")
      refute has_element?(view, "#env-file-empty")

      view |> form("#env-file-form") |> render_change(%{"env_file" => %{"variables_sort" => ["0", "1", "new"]}})

      assert has_element?(view, "input[type=password][aria-label=Value]")
      assert has_element?(view, "input[type=checkbox][aria-label=Remove]")
      refute has_element?(view, "[id^=env-name-error-]")
      assert view |> render() |> Floki.parse_document!() |> Floki.find("#env-file-form tbody tr") |> length() == 3

      view
      |> form("#env-file-form", %{"env_file" => %{"variables" => %{"2" => %{"name" => "NEW", "value" => "1"}}}})
      |> render_change()

      view |> element("#save-project-button") |> render_click()

      assert has_element?(view, "#env-file-saved", "Saved, and written to 2 task checkouts")
      assert Repo.reload!(app).env_file == "FOO=bar\nBAZ=\"q x\"\nNEW=1\n"

      for checkout <- checkouts do
        env_path = Path.join(checkout, ".env")
        assert_received {:put_sandbox_files, ^checkout, [%{path: ^env_path, data: data} | _exclude]}
        assert data =~ "\nBAZ=\"q x\"\nNEW=1\n"
      end

      view |> form("#env-file-form") |> render_change()
      refute has_element?(view, "#env-file-saved")
    end

    test "a project with no .env says it has no variables yet, and saves the rows added", %{
      admin_conn: conn,
      app: app
    } do
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      assert has_element?(view, "#env-file-empty", "No variables yet.")
      assert has_element?(view, "#env-file-empty", "Rail keeps them encrypted")

      view |> form("#env-file-form") |> render_change(%{"env_file" => %{"variables_sort" => ["new"]}})
      refute has_element?(view, "#env-file-empty")

      view
      |> form("#env-file-form", %{"env_file" => %{"variables" => %{"0" => %{"name" => "ONLY", "value" => ""}}}})
      |> render_change()

      view |> element("#save-project-button") |> render_click()

      assert Repo.reload!(app).env_file == "ONLY=\n"
    end

    test "a removed row is gone from the file, and every row removed empties it", %{admin_conn: conn, app: app} do
      app |> Project.env_file_changeset("FOO=1\nBAR=2\n") |> Repo.update!()
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      view |> form("#env-file-form") |> render_change(%{"env_file" => %{"variables_drop" => ["0"]}})
      refute has_element?(view, "input[aria-label=Name][value=FOO]")
      assert has_element?(view, "input[aria-label=Name][value=BAR]")

      view |> element("#save-project-button") |> render_click()
      assert Repo.reload!(app).env_file == "BAR=2\n"

      view |> form("#env-file-form") |> render_change(%{"env_file" => %{"variables_drop" => ["0"]}})
      assert has_element?(view, "#env-file-empty")

      view |> element("#save-project-button") |> render_click()
      assert Repo.reload!(app).env_file == ""
    end

    test "a repeated name or one that is no variable name is shown on its row, and nothing is written", %{
      admin_conn: conn,
      app: app
    } do
      app |> Project.env_file_changeset("FOO=1\nBAR=2\n") |> Repo.update!()
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      view
      |> form("#env-file-form", %{"env_file" => %{"variables" => %{"0" => %{"name" => "FOO"}, "1" => %{"name" => "FOO"}}}})
      |> render_change()

      view |> element("#save-project-button") |> render_click()

      assert has_element?(view, "[id^=env-name-error-]", "FOO is already set above")
      assert has_element?(view, "input[aria-label=Name][aria-invalid=true][value=FOO]")
      refute has_element?(view, "#env-file-saved")
      assert Repo.reload!(app).env_file == "FOO=1\nBAR=2\n"
      refute_received {:put_sandbox_files, _checkout, _files}

      view
      |> form("#env-file-form", %{"env_file" => %{"variables" => %{"1" => %{"name" => "redis url"}}}})
      |> render_change()

      assert has_element?(view, "[id^=env-name-error-]", "Use letters, digits and _, not starting with a digit")
    end

    test "unsaved .env rows stay on the screen when the project changes elsewhere", %{admin_conn: conn, app: app} do
      app |> Project.env_file_changeset("FOO=1\n") |> Repo.update!()
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      view
      |> form("#env-file-form", %{"env_file" => %{"variables" => %{"0" => %{"name" => "TYPED", "value" => "2"}}}})
      |> render_change()

      {:ok, app} = Projects.update_project(system_scope(), app, %{"name" => "Renamed elsewhere"})

      {:ok, _written} =
        Projects.save_env_file(system_scope(), app, %{"variables" => %{"0" => %{"name" => "LATER", "value" => "3"}}})

      assert has_element?(view, "#project-title", "Renamed elsewhere")
      assert has_element?(view, "input[aria-label=Name][value=TYPED]")
      refute has_element?(view, "input[aria-label=Name][value=LATER]")
      assert has_element?(view, "#index-env-unsaved")
    end

    test "a checkout whose .env cannot be written is named, the others are written, and a change clears it", %{
      admin_conn: conn,
      app: app,
      checkouts: [refused, written]
    } do
      test = self()

      stub(Rail.Tools, :put_sandbox_files, fn
        %{checkout_path: ^refused}, _files ->
          {:error, :eacces}

        task, files ->
          send(test, {:put_sandbox_files, task.checkout_path, files})
          :ok
      end)

      app |> Project.env_file_changeset("FOO=1\n") |> Repo.update!()
      assert {:ok, view, _html} = live(conn, ~p"/settings/projects/#{app.id}")

      view
      |> form("#env-file-form", %{"env_file" => %{"variables" => %{"0" => %{"name" => "FOO", "value" => "2"}}}})
      |> render_change()

      view |> element("#save-project-button") |> render_click()

      assert has_element?(view, "#env-file-saved", "Saved, and written to 1 task checkout")
      assert has_element?(view, "#env-file-refused-0", "Not written to #{refused}: #{refused}/.env: :eacces.")
      refute has_element?(view, "#env-file-refused-1")
      assert_received {:put_sandbox_files, ^written, [%{data: "# >>> " <> _block} | _exclude]}

      view |> form("#env-file-form") |> render_change()
      refute has_element?(view, "#env-file-refused-0")
    end
  end
end
