defmodule RailWeb.Settings.ProjectsLiveTest do
  use RailWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Rail.Projects
  alias Rail.Projects.Schemas.Project
  alias Rail.Scope
  alias Rail.Users
  alias Rail.Users.Schemas.User

  setup %{conn: conn} do
    id = System.unique_integer([:positive])

    assert {:ok, %User{} = admin_user} =
             Users.register_oauth_user(%{
               github_id: "admin_gh_#{id}",
               login: "admin_user_#{id}",
               name: "Admin User #{id}",
               email: "admin_#{id}@example.com",
               avatar_url: "https://example.com/avatar_#{id}.png",
               admin: true
             })

    admin_token = Users.generate_user_session_token(admin_user)

    admin_conn =
      conn
      |> Map.replace!(:secret_key_base, RailWeb.Endpoint.config(:secret_key_base))
      |> init_test_session(%{})
      |> put_session(:user_token, admin_token)

    assert {:ok, %User{} = regular_user} =
             Users.register_oauth_user(%{
               github_id: "regular_gh_#{id}",
               login: "regular_user_#{id}",
               name: "Regular User #{id}",
               email: "regular_#{id}@example.com",
               avatar_url: "https://example.com/avatar_regular_#{id}.png",
               admin: false
             })

    regular_token = Users.generate_user_session_token(regular_user)

    regular_conn =
      conn
      |> Map.replace!(:secret_key_base, RailWeb.Endpoint.config(:secret_key_base))
      |> init_test_session(%{})
      |> put_session(:user_token, regular_token)

    %{
      conn: conn,
      admin_conn: admin_conn,
      admin_user: admin_user,
      regular_conn: regular_conn,
      regular_user: regular_user
    }
  end

  test "redirects an unauthenticated user to the sign-in page", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/settings/projects")
  end

  test "redirects non-admin user to /", %{regular_conn: conn} do
    assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/settings/projects")
  end

  test "lists registered projects with details", %{admin_conn: conn, admin_user: admin} do
    scope = Scope.for_user(admin)
    id = System.unique_integer([:positive])

    assert {:ok, %Project{id: p1_id}} =
             Projects.create_project(scope, %{
               name: "Active App",
               github_repo: "example/active-#{id}",
               github_installation_id: 111,
               key: "ACTPRJ",
               default_branch: "main",
               active: true
             })

    assert {:ok, %Project{id: p2_id}} =
             Projects.create_project(scope, %{
               name: "Inactive App",
               github_repo: "example/inactive-#{id}",
               github_installation_id: 222,
               key: "INACT",
               default_branch: "main",
               active: false
             })

    assert {:ok, view, html} = live(conn, ~p"/settings/projects")
    refute has_element?(view, "#empty-projects-message")

    assert has_element?(view, "#project-item-#{p1_id}")
    assert has_element?(view, "#project-item-#{p2_id}")

    assert html =~ "Active App"
    assert html =~ "Inactive App"
    assert html =~ "example/active-#{id}"
    assert html =~ "ACTPRJ"
    assert html =~ "INACT"
    assert has_element?(view, "#project-status-#{p1_id}", "Active")
    assert has_element?(view, "#project-status-#{p2_id}", "Inactive")
    assert has_element?(view, "#open-project-#{p1_id}[href='/settings/projects/#{p1_id}']")
    refute has_element?(view, "#edit-project-#{p1_id}")
    refute has_element?(view, "#env-file-project-#{p1_id}")
  end

  test "lists each project's CI CPUs, or that it has no CI", %{admin_conn: conn, admin_user: admin} do
    id = System.unique_integer([:positive])

    {:ok, %Project{id: four_id}} =
      Projects.create_project(Scope.for_user(admin), %{
        name: "Four",
        github_repo: "example/four-#{id}",
        github_installation_id: 337,
        key: "FOUR",
        default_branch: "main",
        ci_command: "mise run ci",
        ci_reserved_cpus: 4
      })

    {:ok, %Project{id: one_id}} =
      Projects.create_project(Scope.for_user(admin), %{
        name: "One",
        github_repo: "example/one-#{id}",
        github_installation_id: 338,
        key: "ONEPRJ",
        default_branch: "main",
        ci_command: "mix test"
      })

    {:ok, %Project{id: none_id}} =
      Projects.create_project(Scope.for_user(admin), %{
        name: "None",
        github_repo: "example/none-#{id}",
        github_installation_id: 339,
        key: "NONE",
        default_branch: "main",
        ci_reserved_cpus: 2
      })

    {:ok, view, _html} = live(conn, ~p"/settings/projects")

    assert has_element?(view, "#project-ci-#{four_id}", "CI: 4 CPUs")
    assert has_element?(view, "#project-ci-#{one_id}", "CI: 1 CPU")
    refute has_element?(view, "#project-ci-#{one_id}", "CPUs")
    assert has_element?(view, "#project-ci-#{none_id}", "CI: No CI")
  end

  test "a row opens its project's page, and New Project opens the page that makes one", %{
    admin_conn: conn,
    project: project
  } do
    assert {:ok, view, _html} = live(conn, ~p"/settings/projects")

    assert {:ok, page, _html} =
             view |> element("#open-project-#{project.id}") |> render_click() |> follow_redirect(conn)

    assert has_element?(page, "#project-title", project.name)

    assert {:ok, view, _html} = live(conn, ~p"/settings/projects")

    assert {:ok, page, _html} =
             view |> element("#new-project-button") |> render_click() |> follow_redirect(conn)

    assert has_element?(page, "#save-project-button", "Create project")
  end

  test "a project edited anywhere shows here, and the others stay listed", %{
    admin_conn: conn,
    admin_user: admin
  } do
    scope = Scope.for_user(admin)
    id = System.unique_integer([:positive])

    {:ok, first} =
      Projects.create_project(scope, %{
        name: "First Project",
        github_repo: "example/p1-#{id}",
        github_installation_id: 111,
        key: "P1PRJ",
        default_branch: "main"
      })

    {:ok, %Project{id: second_id}} =
      Projects.create_project(scope, %{
        name: "Second Project",
        github_repo: "example/p2-#{id}",
        github_installation_id: 222,
        key: "P2PRJ",
        default_branch: "main"
      })

    assert {:ok, view, _html} = live(conn, ~p"/settings/projects")

    {:ok, _first} = Projects.update_project(scope, first, %{"name" => "First Project Renamed", "active" => false})

    assert has_element?(view, "#project-name-#{first.id}", "First Project Renamed")
    assert has_element?(view, "#project-status-#{first.id}", "Inactive")
    assert has_element?(view, "#project-name-#{second_id}", "Second Project")

    send(view.pid, {:project_changed, "prj_000000000000000000000000"})
    send(view.pid, {:pipeline_event, "for another page"})
    assert has_element?(view, "#project-name-#{second_id}", "Second Project")
  end
end
