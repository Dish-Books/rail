defmodule RailWeb.SandboxesLiveTest do
  use RailWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Users

  setup %{conn: conn, project: project} do
    stub(Rail.Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)

    id = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "gh_sandboxes_#{id}",
        login: "sandboxes_#{id}",
        name: "Lucas Stellet",
        email: "sandboxes_#{id}@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})

    {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)
    now = DateTime.utc_now()

    run_on = fn title ->
      issue =
        Repo.insert!(%Issue{
          origin: :form,
          project_id: project.id,
          identifier: "DISH-#{System.unique_integer([:positive])}",
          title: title,
          state: :todo
        })

      task =
        %Task{}
        |> Task.changeset(
          %{
            issue_id: issue.id,
            stage: :engineer,
            branch_name: "sbx-#{issue.id}",
            checkout_path: "/tmp/sbx",
            scratch_path: "/tmp/sbx"
          },
          project.id
        )
        |> Repo.insert!()

      {:ok, run} = Pipeline.create_run(%{task_id: task.id, role_id: engineer.id, status: :running, started_at: now})
      {run, issue}
    end

    sandbox = fn run, attrs ->
      Repo.insert!(
        struct(
          %OsProcess{
            run_id: run.id,
            task_id: run.task_id,
            stream_path: "/dev/null",
            status: :running,
            started_at: DateTime.shift(now, minute: -1),
            reserved_cpus: 1,
            launch: Jason.encode!(%{"executable" => "/bin/true", "args" => [], "env" => %{}, "cwd" => "/tmp"})
          },
          attrs
        )
      )
    end

    {building, building_issue} = run_on.("Recipe costs update when a supplier invoice changes an ingredient price")
    {checking, _issue} = run_on.("Backends page shows each account's remaining usage")

    pod =
      %Sandbox{task_id: building.task_id}
      |> Sandbox.changeset(%{
        status: :running,
        image: "rail-sandbox:test",
        volume: "rail-building",
        container_id: "rail-building-7f2c"
      })
      |> Repo.insert!()

    busy =
      sandbox.(building, %{
        sandbox_id: pod.id,
        reserved_cpus: 2,
        reserved_memory_gb: 6,
        started_at: DateTime.shift(now, minute: -31)
      })

    ci = sandbox.(checking, %{kind: :ci, command: "mix ci"})

    {waiting_run, waiting_issue} = run_on.("Issues list remembers its filters per project")
    _first_turn = sandbox.(waiting_run, %{status: :finished, inserted_at: ~U[2026-09-30 23:59:00.000000Z]})

    next =
      sandbox.(waiting_run, %{
        inserted_at: ~U[2026-10-01 00:01:00.000000Z],
        status: :waiting_for_resources,
        reserved_cpus: 2,
        queued_at: DateTime.shift(now, second: -252)
      })

    {setup_run, _issue} = run_on.("Comments keep edits made after posting")

    behind =
      sandbox.(setup_run, %{kind: :setup, status: :waiting_for_resources, queued_at: DateTime.shift(now, second: -48)})

    {ended_run, _issue} = run_on.("Supplier credit notes reduce the invoice total")
    ended = &sandbox.(ended_run, Map.merge(%{status: :finished, ended_at: DateTime.shift(now, minute: -10)}, &1))
    finished = ended.(%{ended_reason: :finished})
    killed = ended.(%{ended_reason: :out_of_memory, reserved_cpus: 2})
    stopped = ended.(%{ended_reason: :stopped, stopped_by_id: user.id})
    handed_over = ended.(%{ended_reason: :handed_over})
    timed_out = ended.(%{kind: :ci, ended_reason: :timed_out})
    killed_otherwise = ended.(%{ended_reason: :killed})
    never_started = ended.(%{ended_reason: :failed_to_start})
    lost = ended.(%{ended_reason: :sandbox_lost})
    _long_ago = ended.(%{ended_reason: :finished, ended_at: DateTime.shift(now, hour: -2)})

    %{
      conn: log_in_user(conn, user),
      user: user,
      engineer: engineer,
      run_on: run_on,
      sandbox: sandbox,
      now: now,
      building_issue: building_issue,
      waiting_issue: waiting_issue,
      busy: busy,
      ci: ci,
      next: next,
      behind: behind,
      finished: finished,
      killed: killed,
      stopped: stopped,
      handed_over: handed_over,
      timed_out: timed_out,
      killed_otherwise: killed_otherwise,
      never_started: never_started,
      lost: lost
    }
  end

  test "a role without the Sandboxes tab is sent to its own first tab", %{conn: conn} do
    id = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "sandboxes_live_role_#{id}",
        login: "sandboxes_live-role-#{id}",
        email: "sandboxes_live_role_#{id}@example.com"
      })

    for {role, home} <- [tester: "/testing", support: "/support"] do
      {:ok, user} = Users.update_user(system_scope(), user, %{roles: [role]})

      assert {:error, {:redirect, %{to: ^home}}} = live(log_in_user(conn, user), ~p"/sandboxes")
    end
  end

  test "a turn whose task is gone shows no row, and the page still loads", %{
    conn: conn,
    now: now,
    run_on: run_on,
    sandbox: sandbox
  } do
    {%{task_id: task_id} = run, _issue} = run_on.("Orphaned by an earlier delete")
    %OsProcess{id: sandbox_id} = sandbox.(run, %{status: :finished, ended_at: DateTime.shift(now, minute: -5)})

    Repo.delete!(%Task{id: task_id})

    {:ok, view, _html} = live(conn, ~p"/sandboxes")
    refute has_element?(view, "#ended-#{sandbox_id}")
  end

  test "is a destination of its own, and says what a sandbox is", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/sandboxes")

    assert has_element?(view, "#nav-sandboxes[data-active='true']")
    assert has_element?(view, "#section-title", "Sandboxes")

    assert has_element?(
             view,
             "#sandboxes-intro",
             "Every agent turn, setup and CI command runs in its task's pod in Rail's cluster"
           )
  end

  test "a CI shows what it asks for, not its role's, running and held", %{
    conn: conn,
    run_on: run_on,
    sandbox: sandbox
  } do
    {ci_run, _issue} = run_on.("Comments left on diff lines go to the engineer as one round")
    {turn_run, _issue} = run_on.("Sandboxes page shows what each held run asks for")
    {waiting_ci_run, _issue} = run_on.("A held CI run can be stopped from its task")

    running_ci = sandbox.(ci_run, %{kind: :ci, reserved_cpus: 4, reserved_memory_gb: 8})
    turn = sandbox.(turn_run, %{reserved_cpus: 1})

    waiting_ci =
      sandbox.(waiting_ci_run, %{
        kind: :ci,
        status: :waiting_for_resources,
        reserved_cpus: 4,
        reserved_memory_gb: 8,
        queued_at: DateTime.utc_now()
      })

    {:ok, view, _html} = live(conn, ~p"/sandboxes")

    assert has_element?(view, "#running-#{running_ci.id} [data-qa='requests']", "4 CPUs · 8 GB")
    assert has_element?(view, "#running-#{turn.id} [data-qa='requests']", "1 CPU")
    refute has_element?(view, "#running-#{turn.id} [data-qa='requests']", "GB")
    assert has_element?(view, "#waiting-#{waiting_ci.id} [data-qa='needs']", "4 CPUs · 8 GB")
  end

  test "a platform check and a platform's CI say which platform they are for", %{
    conn: conn,
    now: now,
    run_on: run_on,
    sandbox: sandbox
  } do
    {run, _issue} = run_on.("Daily sales import matches the bank deposit")

    check = sandbox.(run, %{kind: :check, platform: :web, command: "mix test"})
    ios_ci = sandbox.(run, %{kind: :ci, platform: :ios, command: "fastlane test"})

    android_check =
      sandbox.(run, %{
        kind: :check,
        platform: :android,
        status: :finished,
        ended_reason: :finished,
        ended_at: DateTime.shift(now, minute: -2)
      })

    {:ok, view, _html} = live(conn, ~p"/sandboxes")

    assert has_element?(view, "#running-#{check.id} [data-qa='for']", "Platform check · web")
    assert has_element?(view, "#running-#{ios_ci.id} [data-qa='for']", "CI · iOS")
    assert has_element?(view, "#ended-#{android_check.id} [data-qa='for']", "Platform check · Android")
  end

  test "lists what is held oldest first, with what each asks for", %{
    conn: conn,
    next: next,
    behind: behind,
    waiting_issue: waiting_issue
  } do
    {:ok, view, html} = live(conn, ~p"/sandboxes")

    assert has_element?(view, "#waiting-sandboxes-title", "Held · oldest first")
    assert has_element?(view, "#waiting-#{next.id}", waiting_issue.identifier)
    assert has_element?(view, "#waiting-#{next.id}", "Issues list remembers its filters per project")
    assert has_element?(view, "#waiting-#{next.id} [data-qa='for']", "Turn 2")
    assert has_element?(view, "#waiting-#{next.id} [data-qa='needs']", "2 CPUs")
    assert has_element?(view, "#waiting-for-#{next.id}", "4m")
    assert has_element?(view, "#waiting-#{behind.id} [data-qa='for']", "Setup")

    [first, second] = Regex.scan(~r/id="waiting-(proc_[^"]+)"/, html, capture: :all_but_first)
    assert [first, second] == [[next.id], [behind.id]]
  end

  test "lists what runs, what it asks for, and its task's pod", %{
    conn: conn,
    busy: busy,
    ci: ci,
    building_issue: building_issue,
    run_on: run_on,
    sandbox: sandbox
  } do
    {starting_run, _issue} = run_on.("Invoices page loads while the pod starts")
    {waiting_run, _issue} = run_on.("Pod waits for room in the cluster")

    [starting, waiting] =
      for {run, note} <- [{starting_run, nil}, {waiting_run, "0/3 nodes are available: 3 Insufficient cpu."}] do
        pod =
          %Sandbox{task_id: run.task_id}
          |> Sandbox.changeset(%{status: :starting, image: "rail-sandbox:test", volume: "rail-#{run.id}", note: note})
          |> Repo.insert!()

        sandbox.(run, %{sandbox_id: pod.id})
      end

    {:ok, view, _html} = live(conn, ~p"/sandboxes")

    assert has_element?(view, "#running-sandboxes-title", "Running · 4")
    assert has_element?(view, "#running-#{busy.id}", building_issue.identifier)
    assert has_element?(view, "#running-#{busy.id} [data-qa='for']", "Turn 1")
    assert has_element?(view, "#running-#{busy.id} [data-qa='requests']", "2 CPUs · 6 GB")
    assert has_element?(view, "#running-#{busy.id} [data-qa='pod']", "rail-building-7f2c")
    assert has_element?(view, "#running-#{busy.id} [data-qa='running-for']", "31m")
    assert has_element?(view, "#running-#{starting.id} [data-qa='pod']", "Starting")

    assert has_element?(
             view,
             "#running-#{waiting.id} [data-qa='pod']",
             "Waiting: 0/3 nodes are available: 3 Insufficient cpu."
           )

    assert has_element?(view, "#running-#{ci.id} [data-qa='for']", "CI")
    assert has_element?(view, "#running-#{ci.id} [data-qa='pod']", "—")
  end

  test "lists what ended in the last hour, and how", %{
    conn: conn,
    finished: finished,
    killed: killed,
    stopped: stopped,
    handed_over: handed_over,
    timed_out: timed_out,
    killed_otherwise: killed_otherwise,
    never_started: never_started,
    lost: lost
  } do
    {:ok, view, _html} = live(conn, ~p"/sandboxes")

    assert has_element?(view, "#ended-#{finished.id} [data-qa='ended-how']", "Finished")
    assert has_element?(view, "#ended-#{killed.id} [data-qa='ended-how']", "Killed · its node ran out of memory")
    refute has_element?(view, "#ended-sandboxes thead", "Freed")
    refute has_element?(view, "#ended-#{killed.id} [data-qa='freed']")
    assert has_element?(view, "#ended-#{stopped.id} [data-qa='ended-how']", "Stopped by Lucas Stellet")
    assert has_element?(view, "#ended-#{handed_over.id} [data-qa='ended-how']", "Finished")
    assert has_element?(view, "#ended-#{timed_out.id} [data-qa='ended-how']", "Timed out")
    assert has_element?(view, "#ended-#{killed_otherwise.id} [data-qa='ended-how']", "Killed")
    assert has_element?(view, "#ended-#{never_started.id} [data-qa='ended-how']", "Could not start")
    assert has_element?(view, "#ended-#{lost.id} [data-qa='ended-how']", "Lost its sandbox")
    assert view |> element("#ended-sandboxes tbody") |> render() |> String.split("<tr") |> length() == 9
  end

  test "stopping a run from the line takes it out, and records who stopped it", %{
    conn: conn,
    next: next,
    user: %{id: user_id}
  } do
    {:ok, view, _html} = live(conn, ~p"/sandboxes")

    view |> element("#waiting-#{next.id} button", "Stop") |> render_click()

    refute has_element?(view, "#waiting-#{next.id}")
    assert {:ok, %OsProcess{ended_reason: :stopped, stopped_by_id: ^user_id}} = Tools.get_os_process(next.id)
  end

  test "someone who disconnected GitHub is told to connect it, and Stop stops nothing", %{
    conn: conn,
    next: %{id: next_id},
    user: user
  } do
    {:ok, _user} = Users.unlink_github(Rail.Scope.for_user(user))
    {:ok, view, _html} = live(conn, ~p"/sandboxes")

    view |> element("#waiting-#{next_id} button", "Stop") |> render_click()

    assert has_element?(view, "#flash-error", "Connect GitHub in Connected accounts before you stop a run.")
    assert has_element?(view, "#waiting-#{next_id}")
    assert {:ok, %OsProcess{ended_reason: nil, stopped_by_id: nil}} = Tools.get_os_process(next_id)
  end

  test "another project's sandboxes show no row, and cannot be stopped", %{
    conn: conn,
    engineer: engineer,
    sandbox: sandbox,
    now: now,
    next: next,
    behind: behind
  } do
    {:ok, hidden_project} =
      Projects.create_project(system_scope(), %{
        name: "Hidden Sandboxes",
        github_repo: "example/hidden-sandboxes",
        github_installation_id: 558,
        key: "HSB",
        default_branch: "main"
      })

    issue =
      Repo.insert!(%Issue{
        origin: :form,
        project_id: hidden_project.id,
        identifier: "HSB-1",
        title: "A secret sandbox",
        state: :todo
      })

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          branch_name: "sbx-hidden",
          checkout_path: "/tmp/sbx",
          scratch_path: "/tmp/sbx"
        },
        hidden_project.id
      )
      |> Repo.insert!()

    {:ok, run} = Pipeline.create_run(%{task_id: task.id, role_id: engineer.id, status: :running, started_at: now})
    running = sandbox.(run, %{})
    waiting = sandbox.(run, %{status: :waiting_for_resources, queued_at: DateTime.shift(now, minute: -10)})
    ended = sandbox.(run, %{status: :finished, ended_reason: :finished, ended_at: DateTime.shift(now, minute: -5)})

    {:ok, view, html} = live(conn, ~p"/sandboxes")

    assert has_element?(view, "#running-sandboxes-title", "Running · 2")

    refute has_element?(view, "#running-#{running.id}")
    refute has_element?(view, "#waiting-#{waiting.id}")
    refute has_element?(view, "#ended-#{ended.id}")

    refute html =~ "HSB-1"
    refute html =~ "A secret sandbox"

    assert has_element?(view, "#waiting-#{next.id}")
    assert has_element?(view, "#waiting-#{behind.id}")

    render_hook(view, "stop", %{"run_id" => run.id})
    assert {:ok, %OsProcess{status: :running}} = Tools.get_os_process(running.id)

    {:ok, admin} =
      Users.register_oauth_user(%{github_id: "gh_sandboxes_admin", login: "sbx_admin", email: "sbx@x.com", admin: true})

    {:ok, admin_view, _html} = live(log_in_user(conn, admin), ~p"/sandboxes")

    assert has_element?(admin_view, "#running-#{running.id}", "HSB-1")
    assert has_element?(admin_view, "#waiting-#{waiting.id}")
    assert has_element?(admin_view, "#ended-#{ended.id}")
  end

  test "follows what is held as it is stopped, without a reload", %{conn: conn, behind: behind} do
    {:ok, view, _html} = live(conn, ~p"/sandboxes")

    {:ok, _stopped} = Tools.stop_os_process(system_scope(), behind)
    send(view.pid, :sandboxes_changed)

    refute has_element?(view, "#waiting-#{behind.id}")
    assert has_element?(view, "#ended-#{behind.id} [data-qa='ended-how']", "Stopped")
  end

  test "says so when nothing is held, running or ended", %{conn: conn} do
    {:ok, empty} =
      Projects.create_project(system_scope(), %{
        name: "Quiet Sandboxes",
        github_repo: "example/quiet-sandboxes",
        github_installation_id: 559,
        key: "QSB",
        default_branch: "main"
      })

    {:ok, user} =
      Users.register_oauth_user(%{github_id: "gh_sandboxes_quiet", login: "sbx_quiet", email: "quiet@x.com"})

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [empty.id]})
    {:ok, view, _html} = live(log_in_user(conn, user), ~p"/sandboxes")

    assert has_element?(view, "#waiting-sandboxes", "Nothing is held.")
    assert has_element?(view, "#running-sandboxes", "No sandbox is running.")
    assert has_element?(view, "#ended-sandboxes", "No sandbox ended in the last hour.")
  end
end
