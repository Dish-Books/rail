defmodule RailWeb.Components.NavTest do
  use RailWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Rail.Projects.Schemas.Project
  alias RailWeb.Components.CaptureIssueModal
  alias RailWeb.Components.Nav

  test "nav_rail renders its destinations in order as icons, each named by its title" do
    html =
      render_component(&Nav.nav/1,
        current_scope: temp_user_scope(admin: true),
        current_section: :overview,
        attention_count: 0
      )

    assert html =~ "id=\"navigation-rail\""
    assert html =~ "data-qa=\"navigation_rail\""
    assert html =~ "id=\"brand-mark\""

    assert html =~ "id=\"nav-overview\""
    assert [_before, after_issues] = String.split(html, "id=\"nav-issues\"")
    assert [before_sandboxes, _after_sandboxes] = String.split(after_issues, "id=\"nav-sandboxes\"")
    assert before_sandboxes =~ ~s(id="nav-learnings")
    assert before_sandboxes =~ ~s(href="/learnings")
    refute before_sandboxes =~ "attention-badge"
    assert html =~ ~s(href="/sandboxes")
    assert html =~ "id=\"nav-settings\""
    refute html =~ "?project="

    assert html =~ "data-active=\"true\""

    for label <- ["Overview", "Triage", "Issues", "Learnings", "Sandboxes", "Settings"] do
      assert html =~ ~s(aria-label="#{label}")
    end

    refute html =~ "id=\"rail-toggle\""
    refute html =~ ~r/>\s*Overview\s*</
  end

  test "the Rail mark is a link to Overview for a dev, named Rail, with a focus outline and no hover background" do
    html =
      render_component(&Nav.nav/1,
        current_scope: temp_user_scope(admin: true),
        current_section: :tasks,
        attention_count: 0
      )

    assert [_whole, mark_tag] = Regex.run(~r/(<a[^>]*id="app-brand"[^>]*>)/, html)
    assert mark_tag =~ ~s(href="/")
    assert mark_tag =~ ~s(data-phx-link="redirect")
    assert mark_tag =~ ~s(aria-label="Rail")
    assert mark_tag =~ "focus-visible:outline-2"
    assert mark_tag =~ "cursor-pointer"
    refute mark_tag =~ "hover:"
    assert html =~ ~r/id="app-brand".*id="brand-mark".*id="nav-destinations"/s
  end

  test "nav_rail renders attention badge on overview when attention_count > 0" do
    html_with_badge =
      render_component(&Nav.nav/1,
        current_scope: temp_user_scope(admin: true),
        current_section: :overview,
        attention_count: 4
      )

    assert html_with_badge =~ "id=\"attention-badge\""
    assert html_with_badge =~ "4"

    html_no_badge =
      render_component(&Nav.nav/1,
        current_scope: temp_user_scope(admin: true),
        current_section: :overview,
        attention_count: 0
      )

    refute html_no_badge =~ "id=\"attention-badge\""
  end

  test "the Triage destination sits between Overview and Issues, with its own badge" do
    html =
      render_component(&Nav.nav/1,
        current_scope: temp_user_scope(admin: true),
        current_section: :triage,
        attention_count: 3,
        triage_count: 2
      )

    assert [_before, after_overview] = String.split(html, ~s(id="nav-overview"))
    assert [between, _after] = String.split(after_overview, ~s(id="nav-issues"))
    assert between =~ ~s(id="nav-triage")
    assert between =~ ~s(href="/triage")
    assert between =~ ~s(id="triage-badge")
    assert html =~ ~s(id="attention-badge")

    refute render_component(&Nav.nav/1,
             current_scope: temp_user_scope(admin: true),
             current_section: :triage,
             triage_count: 0
           ) =~
             ~s(id="triage-badge")
  end

  test "the Support destination sits between Overview and Triage, with its own badge, and is active on Support" do
    html =
      render_component(&Nav.nav/1,
        current_scope: temp_user_scope(admin: true),
        current_section: :support,
        attention_count: 0,
        triage_count: 0,
        support_count: 4
      )

    assert [_before, after_overview] = String.split(html, ~s(id="nav-overview"))
    assert [between, _after] = String.split(after_overview, ~s(id="nav-triage"))
    assert between =~ ~r/id="nav-support"[^>]*data-active="true"/
    assert between =~ ~s(href="/support")
    assert between =~ ~s(aria-label="Support")
    assert between =~ ~r/id="support-badge"[^>]*>\s*4\s*</

    refute render_component(&Nav.nav/1,
             current_scope: temp_user_scope(admin: true),
             current_section: :support,
             support_count: 0
           ) =~ "badge"
  end

  test "the Testing destination sits between Triage and Issues, with no badge" do
    html =
      render_component(&Nav.nav/1,
        current_scope: temp_user_scope(admin: true),
        current_section: :testing,
        attention_count: 0,
        triage_count: 0
      )

    assert [_before, after_triage] = String.split(html, ~s(id="nav-triage"))
    assert [between, _after] = String.split(after_triage, ~s(id="nav-issues"))
    assert between =~ ~r/id="nav-testing"[^>]*data-active="true"/
    assert between =~ ~s(href="/testing")
    assert between =~ ~s(aria-label="Testing")
    refute between =~ "badge"
  end

  test "nav_rail active state matches current section" do
    for section <- [:overview, :issues, :sandboxes, :settings] do
      html =
        render_component(&Nav.nav/1,
          current_scope: temp_user_scope(admin: true),
          current_section: section,
          attention_count: 0
        )

      assert html =~ ~r/id="nav-#{section}"[^>]*data-active="true"/
    end

    for sub <- [:connected_accounts, :projects, :workflows, :slack_workspaces] do
      html =
        render_component(&Nav.nav/1,
          current_scope: temp_user_scope(admin: true),
          current_section: sub,
          attention_count: 0
        )

      assert html =~ ~r/id="nav-settings"[^>]*data-active="true"/
    end
  end

  test "top_app_bar renders section title, project pill, theme toggle, and new issue button" do
    p1 = %Project{id: "prj_1", name: "Core API", active: true, key: "COR"}
    p2 = %Project{id: "prj_2", name: "Web UI", active: true, key: "WEB"}

    html =
      render_component(&Nav.top_app_bar/1,
        current_section: :overview,
        current_scope: system_scope(),
        current_project_id: nil,
        projects: [p1, p2],
        theme: "dark",
        show_project_switcher: false
      )

    assert html =~ "id=\"top-app-bar\""
    assert html =~ "phx-hook=\"Shortcuts\""
    assert html =~ "id=\"section-title\""
    assert html =~ "Overview"
    assert html =~ "All projects"
    assert html =~ "id=\"active-project-count\""
    assert html =~ "2"
    assert html =~ "id=\"global-capture-idea-button\""
    assert html =~ "New Issue (⌘N)"
    assert html =~ "id=\"theme-toggle-button\""
    assert html =~ "Switch to Light mode"
  end

  test "top_app_bar offers a way out of the Rail session" do
    html =
      render_component(&Nav.top_app_bar/1,
        current_section: :overview,
        current_scope: system_scope(),
        current_project_id: nil,
        projects: [],
        theme: "dark",
        show_project_switcher: false
      )

    assert html =~ ~s(id="sign-out-button")
    assert html =~ ~s(href="/auth/logout")
    assert html =~ "Sign out of Rail"
  end

  test "top_app_bar renders selected project name when filtered" do
    p1 = %Project{id: "prj_1", name: "Alpha App", active: true, key: "ALP"}

    html =
      render_component(&Nav.top_app_bar/1,
        current_section: :issues,
        current_scope: system_scope(),
        current_project_id: "prj_1",
        projects: [p1],
        theme: "light",
        show_project_switcher: false
      )

    assert html =~ "Alpha App"
    refute html =~ "All projects"
    assert html =~ "Switch to Dark mode"
  end

  test "top_app_bar renders project switcher dialog when open" do
    p1 = %Project{id: "prj_1", name: "Beta Project", active: true, key: "BET"}

    html =
      render_component(&Nav.top_app_bar/1,
        current_section: :backends,
        current_scope: system_scope(),
        current_project_id: "prj_1",
        projects: [p1],
        theme: "dark",
        show_project_switcher: true
      )

    assert html =~ "id=\"project-switcher-dialog\""
    assert html =~ "id=\"project-option-all\""
    assert html =~ "id=\"project-option-prj_1\""
    assert html =~ "Beta Project"
    assert html =~ "BET"
  end

  test "top_app_bar section titles match every destination" do
    titles = [
      {:overview, "Overview"},
      {:issues, "Issues"},
      {:sandboxes, "Sandboxes"},
      {:backends, "Settings"},
      {:settings, "Settings"},
      {:connected_accounts, "Settings"},
      {:projects, "Settings"},
      {:workflows, "Settings"},
      {:users, "Settings"},
      {:roles, "Settings"},
      {:slack_workspaces, "Settings"},
      {:intercom_workspaces, "Settings"},
      {:support, "Support"},
      {:triage, "Triage"},
      {:testing, "Testing"},
      {:learnings, "Learnings"},
      {:tasks, "Task"},
      {:other_custom, "Rail"}
    ]

    for {section, expected_title} <- titles do
      html =
        render_component(&Nav.top_app_bar/1,
          current_section: section,
          current_scope: system_scope(),
          current_project_id: nil,
          projects: [],
          theme: "dark",
          show_project_switcher: false
        )

      assert html =~ expected_title
    end
  end

  test "each role sees only its tabs, and Settings only as an admin" do
    tabs = ["overview", "support", "triage", "testing", "issues", "initiatives", "learnings", "sandboxes", "settings"]

    for {scope, expected} <- [
          {temp_user_scope(roles: [:support]), ["support"]},
          {temp_user_scope(roles: [:tester]), ["testing", "issues", "initiatives"]},
          {temp_user_scope(roles: [:support, :tester]), ["support", "testing", "issues", "initiatives"]},
          {temp_user_scope(roles: [:dev]),
           ["overview", "support", "triage", "testing", "issues", "initiatives", "learnings", "sandboxes"]},
          {temp_user_scope(roles: [:support], admin: true), ["support", "settings"]}
        ] do
      html = render_component(&Nav.nav/1, current_scope: scope, current_section: :overview)

      assert Enum.filter(tabs, &(html =~ ~s(id="nav-#{&1}"))) == expected
    end
  end

  test "the Rail mark takes each role to its first tab" do
    for {role, home} <- [support: "/support", tester: "/testing", dev: "/"] do
      html = render_component(&Nav.nav/1, current_scope: temp_user_scope(roles: [role]), current_section: :tasks)

      assert [_whole, mark_tag] = Regex.run(~r/(<a[^>]*id="app-brand"[^>]*>)/, html)
      assert mark_tag =~ ~s(href="#{home}")
    end
  end

  test "top_app_bar shows New Issue and its dialog only to a role that opens Issues" do
    for {role, shown} <- [support: false, tester: true, dev: true] do
      html =
        render_component(&Nav.top_app_bar/1,
          current_section: :support,
          current_scope: temp_user_scope(roles: [role]),
          projects: []
        )

      assert html =~ ~s(id="global-capture-idea-button") == shown
      assert html =~ ~s(id="#{CaptureIssueModal.id()}") == shown
      assert html =~ ~s(id="user-menu-button")
    end
  end

  test "nav_destination supports custom section id falling back to to_string" do
    html =
      render_component(&Nav.nav_item/1,
        section: :custom_dest,
        active: false,
        label: "Custom Section",
        icon_active: "pi-squares-four-fill",
        icon_inactive: "pi-squares-four",
        href: "/custom",
        attention_count: 0
      )

    assert html =~ "id=\"nav-custom_dest\""
    assert html =~ "Custom Section"
  end
end
