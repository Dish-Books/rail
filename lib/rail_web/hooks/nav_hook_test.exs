defmodule RailWeb.Hooks.NavHookTest do
  use RailWeb.ConnCase, async: true
  use Oban.Testing, repo: Rail.Repo

  import Phoenix.LiveViewTest

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Workers.SyncIssue
  alias Rail.Pipeline
  alias Rail.Projects
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Triage
  alias Rail.Users

  @plan """
  ## Implementation plan

  ### Approach

  Extend the module.

  ### Decisions

  - Decision: one module changes.

  ### Changes

  #### `lib/rail.ex`

  Extends the module.

  Why: it is where the change goes.

  ```elixir sketch
  def go, do: :ok
  ```

  ### Acceptance criteria

  - 1: `lib/rail.ex`

  ### Verification

  - `lib/rail_test.exs`: covers the extension.
  """

  setup %{conn: conn, project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :list_default_branch_paths, fn _project, paths -> if paths == [], do: MapSet.new() end)

    stub(Git, :load_branch_history, fn _task, _rounds ->
      %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
    end)

    {:ok, other_project} =
      Projects.create_project(system_scope(), %{
        name: "Nav Hook Other Project",
        github_repo: "org/nav-hook-other",
        github_installation_id: 13_120,
        key: "OTHNH",
        default_branch: "main",
        active: true
      })

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "gh_nav_hook_selection",
        login: "nav_hook_selection_user",
        email: "nav_hook_selection_user@example.com",
        admin: false
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id, other_project.id]})

    issue =
      %Issue{origin: :form}
      |> Issue.tracker_changeset(%{
        project_id: project.id,
        identifier: "TST-1",
        title: "Issue in the selected project",
        state: :todo
      })
      |> Repo.insert!()

    other_issue =
      %Issue{origin: :form}
      |> Issue.tracker_changeset(%{
        project_id: other_project.id,
        identifier: "OTHNH-1",
        title: "Issue in the other project",
        state: :todo
      })
      |> Repo.insert!()
      |> Repo.preload(:project)

    {:ok, other_task} = Pipeline.create_task(other_issue, :plan)

    %{
      conn: log_in_user(conn, user),
      user: user,
      other_project: other_project,
      issue: issue,
      other_issue: other_issue,
      other_task: other_task
    }
  end

  test "handles switcher and theme events", %{conn: conn, project: project} do
    assert {:ok, view, _html} = live(conn, ~p"/issues")

    render_click(view, "theme_changed", %{"theme" => "light"})
    render_click(view, "toggle_project_switcher", %{})
    assert has_element?(view, "#project-switcher-dialog")

    render_click(view, "close_project_switcher", %{})
    refute has_element?(view, "#project-switcher-dialog")

    render_click(view, "select_project", %{"project_id" => project.id})
    assert_redirect(view, ~p"/project-selection?#{[project_id: project.id, return_to: "/issues"]}")

    assert {:ok, view, _html} = live(conn, ~p"/issues")
    render_click(view, "select_project", %{"project_id" => ""})
    assert_redirect(view, ~p"/project-selection?#{[project_id: "", return_to: "/issues"]}")
  end

  test "opening an issue from another project keeps All projects", %{
    conn: conn,
    issue: issue,
    other_issue: other_issue
  } do
    assert {:ok, view, _html} = live(conn, ~p"/issues/#{other_issue.identifier}")
    assert has_element?(view, "#selected-project-name", "All projects")

    assert {:ok, issues, _html} = view |> element("#nav-issues") |> render_click() |> follow_redirect(conn)
    assert has_element?(issues, "#issue-card-#{issue.id}")
    assert has_element?(issues, "#issue-card-#{other_issue.id}")
  end

  test "opening a task from another project keeps the selected project", %{
    conn: conn,
    project: project,
    issue: issue,
    other_issue: other_issue,
    other_task: other_task
  } do
    conn = init_test_session(conn, %{selected_project_id: project.id})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{other_task.id}")
    assert has_element?(view, "#selected-project-name", project.name)

    assert {:ok, overview, _html} = view |> element("#nav-overview") |> render_click() |> follow_redirect(conn)
    assert has_element?(overview, "#selected-project-name", project.name)

    assert {:ok, issues, _html} = overview |> element("#nav-issues") |> render_click() |> follow_redirect(conn)
    assert has_element?(issues, "#issues-subtitle", project.name)
    assert has_element?(issues, "#issue-card-#{issue.id}")
    refute has_element?(issues, "#issue-card-#{other_issue.id}")
  end

  test "the Issues breadcrumb returns to the list still filtered", %{
    conn: conn,
    project: project,
    issue: issue,
    other_issue: other_issue
  } do
    conn = init_test_session(conn, %{selected_project_id: project.id})

    assert {:ok, view, _html} = live(conn, ~p"/issues/#{other_issue.identifier}")

    assert {:ok, issues, _html} = view |> element("#issue-back-link") |> render_click() |> follow_redirect(conn)
    assert has_element?(issues, "#issues-subtitle", project.name)
    assert has_element?(issues, "#issue-card-#{issue.id}")
    refute has_element?(issues, "#issue-card-#{other_issue.id}")
  end

  test "a page whose URL names no project keeps the selection", %{
    conn: conn,
    project: project,
    other_task: other_task
  } do
    conn = init_test_session(conn, %{selected_project_id: project.id})

    assert {:ok, issues, _html} = live(conn, ~p"/issues")
    assert has_element?(issues, "#selected-project-name", project.name)

    assert {:ok, task, _html} = live(conn, ~p"/tasks/#{other_task.id}")
    assert has_element?(task, "#selected-project-name", project.name)
  end

  test "a project in the URL does not change the selection", %{
    conn: conn,
    project: project,
    other_project: other_project,
    other_issue: other_issue
  } do
    conn = init_test_session(conn, %{selected_project_id: project.id})

    assert {:ok, view, _html} = live(conn, ~p"/issues?project=#{other_project.id}")
    assert has_element?(view, "#selected-project-name", project.name)
    refute has_element?(view, "#issue-card-#{other_issue.id}")
  end

  describe "a user granted only one project" do
    setup %{
      conn: conn,
      user: user,
      project: project,
      issue: issue,
      other_project: other_project,
      other_task: other_task
    } do
      {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})

      for issue_id <- [issue.id, other_task.issue_id] do
        Issue |> Repo.get!(issue_id) |> Ecto.Changeset.change(owner_user_id: user.id) |> Repo.update!()
      end

      {:ok, admin} =
        Users.register_oauth_user(%{
          github_id: "gh_nav_hook_admin",
          login: "nav_hook_admin",
          email: "nav_hook_admin@example.com",
          admin: true
        })

      {:ok, other_role} =
        Roles.create_role(system_scope(), other_project, %{
          stage: :plan,
          name: "Product",
          model: "claude-opus-5-5",
          system_prompt: "You write tickets.",
          cli: :claude
        })

      {:ok, role} = Roles.get_role(project_id: project.id, stage: :plan)
      {:ok, task} = Pipeline.create_task(Repo.preload(issue, :project), :plan)
      now = DateTime.utc_now()

      for {task, role} <- [{task, role}, {other_task, other_role}] do
        {:ok, _done} =
          Pipeline.create_run(%{
            task_id: task.id,
            role_id: role.id,
            status: :finished,
            stage_outcome: :done,
            started_at: DateTime.shift(now, hour: -1),
            completed_at: now
          })
      end

      %{project: triage_project} = triage_project()
      %{workspace: workspace, channel: channel} = connect_slack_channel(triage_project)
      {:ok, thread} = Triage.handle_slack_event(workspace, slack_message_event(channel, %{}))
      triage_with(thread, %{"title" => "Elsewhere", "items" => [triage_bug()]})

      %{conn: log_in_user(conn, user), admin: admin, admin_conn: log_in_user(conn, admin), triage_project: triage_project}
    end

    test "sees only that project in the switcher, and the badges count only its work", %{
      conn: conn,
      project: project,
      other_project: other_project
    } do
      assert {:ok, view, _html} = live(conn, ~p"/issues")

      assert has_element?(view, "#active-project-count", "1")
      view |> element("#project-switcher-button") |> render_click()
      assert has_element?(view, "#project-option-#{project.id}")
      refute has_element?(view, "#project-option-#{other_project.id}")

      assert has_element?(view, "#attention-badge", "1")
      refute has_element?(view, "#triage-badge")
    end

    test "an admin sees every project, and the badges count all of them", %{
      admin_conn: admin_conn,
      admin: admin,
      issue: issue,
      other_task: other_task,
      project: project,
      other_project: other_project,
      triage_project: triage_project
    } do
      for issue_id <- [issue.id, other_task.issue_id] do
        Issue |> Repo.get!(issue_id) |> Ecto.Changeset.change(owner_user_id: admin.id) |> Repo.update!()
      end

      assert {:ok, view, _html} = live(admin_conn, ~p"/issues")

      view |> element("#project-switcher-button") |> render_click()

      for %{id: id} <- [project, other_project, triage_project] do
        assert has_element?(view, "#project-option-#{id}")
      end

      assert has_element?(view, "#attention-badge", "2")
      assert has_element?(view, "#triage-badge", "1")
    end

    test "a tester gets no Triage badge while a thread waits, and neither badge is counted", %{
      conn: conn,
      user: user,
      triage_project: triage_project
    } do
      {:ok, _user} = Users.update_user(system_scope(), user, %{project_ids: [triage_project.id], roles: [:tester]})
      reject(&Triage.count_triage_threads/1)
      reject(&Pipeline.count_attention/1)

      assert {:ok, view, _html} = live(conn, ~p"/testing")

      refute has_element?(view, "#nav-triage")
      refute has_element?(view, "#triage-badge")
      refute has_element?(view, "#attention-badge")
      refute "attention" in Registry.keys(Rail.PubSub, view.pid)
    end

    test "a dev with the thread's project gets a Triage badge of one", %{
      conn: conn,
      user: user,
      triage_project: triage_project
    } do
      {:ok, _user} = Users.update_user(system_scope(), user, %{project_ids: [triage_project.id], roles: [:dev]})

      assert {:ok, view, _html} = live(conn, ~p"/testing")

      assert has_element?(view, "#triage-badge", "1")
    end

    test "a selected project they lost access to is neither listed nor selected on the next page", %{
      conn: conn,
      issue: issue,
      other_project: other_project,
      other_issue: other_issue
    } do
      conn = init_test_session(conn, %{selected_project_id: other_project.id})

      assert {:ok, view, _html} = live(conn, ~p"/issues")
      assert has_element?(view, "#selected-project-name", "All projects")
      assert has_element?(view, "#issue-card-#{issue.id}")
      refute has_element?(view, "#issue-card-#{other_issue.id}")

      view |> element("#project-switcher-button") |> render_click()
      refute has_element?(view, "#project-option-#{other_project.id}")
    end
  end

  describe "the Overview badge" do
    setup %{user: user, project: project, issue: issue} do
      issue = issue |> Ecto.Changeset.change(owner_user_id: user.id) |> Repo.update!() |> Repo.preload(:project)
      {:ok, task} = Pipeline.create_task(issue, :plan)
      {:ok, role} = Roles.get_role(project_id: project.id, stage: :plan)

      {:ok, teammate} =
        Users.register_oauth_user(%{
          github_id: "gh_nav_hook_teammate",
          login: "nav_hook_teammate",
          email: "nav_hook_teammate@example.com"
        })

      {:ok, teammate} = Users.update_user(system_scope(), teammate, %{project_ids: [project.id]})
      %{issue: issue, task: task, role: role, teammate: teammate}
    end

    test "a task page's badge goes once its plan is approved, without a reload", %{
      conn: conn,
      task: task,
      role: role
    } do
      stub(Git, :get_or_create_checkout, fn _project, task -> {:ok, task.checkout_path} end)
      stub(Git, :branch_fingerprint, fn _path -> %{head_sha: String.duplicate("a", 40), dirty_digest: "clean"} end)
      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned, task: task}} end)

      checkout_path = Path.join(System.tmp_dir!(), "rail_nav_hook_#{System.unique_integer([:positive])}")
      Enum.each([checkout_path, checkout_path <> ".git"], &File.mkdir_p!/1)
      on_exit(fn -> File.rm_rf(checkout_path) end)
      {:ok, task} = Pipeline.update_task(task, %{checkout_path: checkout_path})
      on_exit(fn -> File.rm_rf(task.scratch_path) end)
      {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Approved title", description: "The approved ticket body."})
      {:ok, _plan} = Pipeline.save_plan(task, %{plan: @plan})

      {:ok, run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: role.id,
          status: :finished,
          stage_outcome: :done,
          started_at: DateTime.utc_now()
        })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#attention-badge", "1")

      assert {:ok, _approved} = Pipeline.approve_plan(system_scope(), run)
      assert has_element?(view, "#attention-badge", "1")

      eventually(fn -> refute has_element?(view, "#attention-badge") end, 3_000)
    end

    test "a run that stops to ask its owner shows on every open page, and two quick changes recount once", %{
      conn: conn,
      task: task,
      role: role
    } do
      {:ok, run} =
        Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

      assert {:ok, first, _html} = live(conn, ~p"/issues")
      assert {:ok, second, _html} = live(conn, ~p"/issues")
      refute has_element?(first, "#attention-badge")
      refute has_element?(second, "#attention-badge")

      test_pid = self()

      stub(Pipeline, :count_attention, fn opts ->
        send(test_pid, {:counted, self()})
        call_original(Pipeline, :count_attention, [opts])
      end)

      {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input})
      {:ok, _blocked} = Pipeline.update_run(blocked, %{error: "Asked a question"})

      for %{pid: pid} = view <- [first, second] do
        assert_receive {:counted, ^pid}, 3_000
        refute_receive {:counted, ^pid}, 500
        assert has_element?(view, "#attention-badge", "1")
      end
    end

    test "assigning a waiting issue to them adds it to their badge, and assigning it on takes it away", %{
      conn: conn,
      user: user,
      issue: %{id: issue_id} = issue,
      task: task,
      role: role,
      teammate: teammate
    } do
      {:ok, _blocked} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: role.id,
          status: :blocked_on_input,
          started_at: DateTime.utc_now()
        })

      {:ok, issue} = Issues.assign_issue(system_scope(), issue, nil)
      assert {:ok, view, _html} = live(conn, ~p"/issues")
      refute has_element?(view, "#attention-badge")

      {:ok, issue} = Issues.assign_issue(system_scope(), issue, user.id)
      assert_enqueued(worker: SyncIssue, args: %{issue_id: issue_id})
      assert :ok = perform_job(SyncIssue, %{issue_id: issue_id})
      eventually(fn -> assert has_element?(view, "#attention-badge", "1") end, 3_000)

      {:ok, _issue} = Issues.assign_issue(system_scope(), issue, teammate.id)
      assert :ok = perform_job(SyncIssue, %{issue_id: issue_id})
      eventually(fn -> refute has_element?(view, "#attention-badge") end, 3_000)
    end

    test "a waiting issue marked Done leaves the badge", %{conn: conn, issue: issue, task: task, role: role} do
      {:ok, _blocked} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: role.id,
          status: :blocked_on_input,
          started_at: DateTime.utc_now()
        })

      assert {:ok, view, _html} = live(conn, ~p"/issues")
      assert has_element?(view, "#attention-badge", "1")

      assert {:ok, %Issue{state: :done}} =
               Issues.set_issue_status(system_scope(), issue, %{id: "done", name: "Done", state: :done})

      eventually(fn -> refute has_element?(view, "#attention-badge") end, 3_000)
    end

    test "a run on a teammate's task recounts and leaves the badge alone", %{
      conn: conn,
      issue: issue,
      task: task,
      role: role,
      teammate: teammate
    } do
      issue |> Ecto.Changeset.change(owner_user_id: teammate.id) |> Repo.update!()

      {:ok, run} =
        Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

      assert {:ok, %{pid: pid} = view, _html} = live(conn, ~p"/issues")

      {:ok, _blocked} = Pipeline.update_run(run, %{status: :blocked_on_input})
      assert :sys.get_state(pid).socket.assigns.attention_recount_scheduled

      eventually(fn -> refute :sys.get_state(pid).socket.assigns.attention_recount_scheduled end, 3_000)
      refute has_element?(view, "#attention-badge")
    end

    test "a page other than Overview listens for changes, and Overview counts on its own", %{conn: conn} do
      assert {:ok, %{pid: issues_pid}, _html} = live(conn, ~p"/issues")
      assert {:ok, %{pid: overview_pid}, _html} = live(conn, ~p"/")

      assert "attention" in Registry.keys(Rail.PubSub, issues_pid)
      refute "attention" in Registry.keys(Rail.PubSub, overview_pid)
    end
  end

  test "every page says so when a backend was signed out with nobody signing it out", %{conn: conn} do
    backend =
      Repo.insert!(
        Backend.changeset(%Backend{}, %{
          name: :claude,
          executable_path: "/bin/sleep",
          label: "work"
        })
      )

    assert {:ok, view, _html} = live(conn, ~p"/issues")
    refute has_element?(view, "[data-qa=lost_backend_banner]")

    Repo.update!(Backend.usage_changeset(backend, %{status: :signed_out, session_lost_at: DateTime.utc_now()}))

    assert {:ok, view, _html} = live(conn, ~p"/issues")
    assert has_element?(view, "#lost-backend-banner-#{backend.id}", "The work backend lost its sign-in")
    assert has_element?(view, "#lost-backend-banner-#{backend.id} a[href='/settings/backends']")
  end
end
