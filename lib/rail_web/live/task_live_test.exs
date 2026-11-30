defmodule RailWeb.TaskLiveTest do
  use RailWeb.ConnCase, async: true
  use Oban.Testing, repo: Rail.Repo

  import Ecto.Query
  import Mimic
  import Phoenix.LiveViewTest
  import Rail.Git.Utils.ParseDiff
  import Rail.Pipeline.Utils.BuildTask
  import RailWeb.Utils.BuildDocumentBlocks

  alias Phoenix.Socket.Message
  alias Rail.Git
  alias Rail.GitHub.Client
  alias Rail.Issues
  alias Rail.Issues.Clients.ObjectStorage
  alias Rail.Issues.Schemas.Comment
  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Schemas.IssueStage
  alias Rail.Learnings
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DiffComment
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.RunEvent
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Workers.CleanupMergedTask
  alias Rail.Projects
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Scope
  alias Rail.Tools
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.BrowserSession
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users
  alias Rail.Workflows.Schemas.Workflow
  alias Rail.Workflows.Schemas.WorkflowDefinition

  # Stubbed, never called, so it is named rather than imported.
  @clock RailWeb.Utils.MonotonicMs

  # The smallest plan the structure allows: one decision, one card and one criterion, and no data changes.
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
    # What is merged is read from the project's clone, which another test may have made, so reading it here
    # would spawn git: these pages see nothing on the default branch, as when there is no clone.
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :list_default_branch_paths, fn _project, paths -> if paths == [], do: MapSet.new() end)
    # A task discarded, cleaned up or sent back to Plan takes its worktree and branch in that clone with it.
    stub(Git, :remove_worktree, fn _clone_path, _worktree_path -> :ok end)
    stub(Git, :delete_branch, fn _clone_path, _branch -> :ok end)
    # The Issue tab reads blockers only when a test here asks.
    stub(Issues, :get_blockers, fn _issues -> %{} end)

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "gh_task_live",
        login: "task_live_user",
        email: "task_live_user@example.com",
        admin: true
      })

    scope = Scope.for_user(user)

    {:ok, backend} = Tools.create_backend(system_scope(), %{name: :claude, executable_path: "/usr/bin/true"})

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :plan)

    # Inserted with the identifier the tests name it by.
    issue =
      %Issue{}
      |> Issue.changeset(%{
        project_id: project.id,
        identifier: "TLV-1",
        title: "Task Live Issue",
        description: "Task Live Issue",
        state: :todo
      })
      |> Repo.insert!()
      |> Map.put(:project, project)

    {:ok, task} = Pipeline.create_task(issue, :plan)
    File.mkdir_p!(Path.join(task.scratch_path, "tickets"))
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        stage_outcome: :done,
        started_at: DateTime.utc_now()
      })

    %{
      conn: log_in_user(conn, user),
      scope: scope,
      backend: backend,
      project: project,
      issue: issue,
      task: task,
      role: role,
      run: run
    }
  end

  test "a support person is sent to Support, ahead of the GitHub check", %{conn: conn} do
    id = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "task_live_role_#{id}",
        login: "task_live-role-#{id}",
        email: "task_live_role_#{id}@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{role: :support})
    {:ok, user} = Users.unlink_github(Scope.for_user(user))

    assert {:error, {:redirect, %{to: "/support"}}} =
             live(log_in_user(conn, user), ~p"/tasks/tsk_01m7xfs1xpe4w74g5spsve63hm")
  end

  test "a plan sent to the tech leads reads Ready for tech lead in the header", %{conn: conn, task: task} do
    round = Repo.insert!(%Round{task_id: task.id, number: 1, plan: "A plan."})
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    assert has_element?(view, "#task-status-chip", "Review the plan")
    refute has_element?(view, "#task-status-chip .pi-seal-check")

    round |> Round.ready_changeset(nil) |> Repo.update!()
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#task-status-chip.text-amber-700 .pi-seal-check")
    assert has_element?(view, "#task-status-chip", "Ready for tech lead")
  end

  # Nothing is built at Plan, so the Browser item waits for the browser Plan opens to look at the app.
  test "at Plan the Browser item shows only once the Plan designer's browser is open", %{conn: conn, task: task} do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    refute has_element?(view, "#review-item-browser")

    Repo.insert!(%BrowserSession{task_id: task.id, name: "plan", status: :running, started_at: DateTime.utc_now()})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=browser")
    assert has_element?(view, "#review-item-browser[title='Browser: 1 browser · idle']")
    assert has_element?(view, "#review-browser-plan", "Plan designer")
    refute has_element?(view, "#review-item-diff")
  end

  test "the header names the issue, its branch and what the run is doing", %{conn: conn, task: task} do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "[data-qa='task_detail_title']", "Task Live Issue")
    assert has_element?(view, "[data-qa='task_issue_identifier']", "TLV-1")
    assert has_element?(view, "[data-qa='task_branch_name']", task.worktree_name)
    assert has_element?(view, "[data-qa='task_status_chip']", "Review the plan")
  end

  test "the Rail mark opens Overview with the picked project still picked", %{
    conn: conn,
    project: project,
    task: task
  } do
    conn = init_test_session(conn, %{selected_project_id: project.id})
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert {:error, {:live_redirect, %{to: "/"}}} = redirect = view |> element("#app-brand") |> render_click()

    assert {:ok, view, _html} = follow_redirect(redirect, conn)
    assert has_element?(view, "#nav-overview[data-active='true']")
    assert has_element?(view, "#selected-project-name", project.name)
  end

  test "a workflow's task names the workflow and its stages after the PR, linked to Settings for anyone on the project",
       %{
         conn: conn,
         project: project,
         issue: issue,
         task: task
       } do
    workflow =
      Repo.insert!(%Workflow{
        project_id: project.id,
        path: ".rail/workflows/flaky-test-sweep.yml",
        definition: %WorkflowDefinition{name: "Flaky test sweep", schedule: "0 6 * * *", instructions: "Sweep."},
        next_run_at: ~U[2026-10-12 06:00:00Z]
      })

    issue
    |> Ecto.Changeset.change(workflow_id: workflow.id, skipped_steps: [:product, :design, :architect, :demo])
    |> Repo.update!()

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, ~s(#task-workflow a#task-workflow-link[href="/settings/workflows"]), "Flaky test sweep")
    assert has_element?(view, "#task-stage-sequence-stages", "Implement › Review")
    assert has_element?(view, "#task-stage-sequence-skips", "skips plan and demo")

    # Only a workflow change on the task's project reads the task again.
    Phoenix.PubSub.broadcast(Rail.PubSub, "workflows", {:workflows_changed, "prj_elsewhere"})

    workflow
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_embed(:definition, %{name: "Flake sweep"})
    |> Repo.update!()

    assert has_element?(view, "#task-workflow-link", "Flaky test sweep")

    Phoenix.PubSub.broadcast(Rail.PubSub, "workflows", {:workflows_changed, project.id})
    assert has_element?(view, "#task-workflow-link", "Flake sweep")

    {:ok, member} =
      Users.register_oauth_user(%{github_id: "gh_task_live_member", login: "member", email: "member@example.com"})

    {:ok, member} = Users.update_user(system_scope(), member, %{project_ids: [project.id]})

    assert {:ok, view, _html} = live(log_in_user(build_conn(), member), ~p"/tasks/#{task.id}")

    assert has_element?(view, ~s(#task-workflow a#task-workflow-link[href="/settings/workflows"]), "Flake sweep")
  end

  test "a task with every Plan step off reads Plan as off, with the issue as its ticket and no plan or design", %{
    conn: conn,
    issue: issue,
    task: task
  } do
    issue = issue |> Ecto.Changeset.change(skipped_steps: [:product, :design, :architect]) |> Repo.update!()
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer})
    {:ok, round} = Pipeline.create_round(task)
    round |> Round.approve_changeset(nil) |> Round.issue_ticket_changeset(issue) |> Repo.update!()

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    assert has_element?(view, "#review-item-plan[title='Plan: Off for this workflow']")
    assert has_element?(view, "#plan-ticket-from-issue", "Task Live Issue")
    assert has_element?(view, "#plan-design-off")
    assert has_element?(view, "#plan-plan-off")
    refute has_element?(view, "#task-approve-plan")
  end

  test "a hand-filed task names no workflow and no stages in its header", %{conn: conn, task: task} do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    refute has_element?(view, "#task-workflow")
    refute has_element?(view, "#task-stage-sequence")
  end

  test "the header's identifier opens the issue in a new tab, and stays text with no address", %{
    conn: conn,
    task: task,
    issue: issue
  } do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    assert has_element?(view, "span#task-issue-identifier", "TLV-1")
    refute has_element?(view, "#task-issue-link")

    issue |> Issue.tracker_changeset(%{url: "https://rail.test/issues/#{issue.id}"}) |> Repo.update!()
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(
             view,
             "a#task-issue-link[href='https://rail.test/issues/#{issue.id}'][target='_blank'][rel='noopener noreferrer'][title='Open TLV-1']",
             "TLV-1"
           )

    refute has_element?(view, "#task-issue-identifier")
    assert has_element?(view, "span[data-qa='task_branch_name']", task.worktree_name)
  end

  test "the header reads the task's own stage, not the tab a stage with no run falls back to", %{
    conn: conn,
    task: task,
    project: project
  } do
    {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)

    # Git is only ever asked through Rail.Git, so the worktree is a directory, on a branch git cannot read.
    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{stage: :review, worktree_path: worktree})

    stub(Git, :load_branch_history, fn _task, _rounds ->
      %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
    end)

    {:ok, _engineer_run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: engineer.id,
        status: :finished,
        stage_outcome: :done,
        started_at: DateTime.utc_now()
      })

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "[data-qa='task_status_chip']", "Queued for Review")
  end

  test "a stage waiting for resources says so, and where it stands in line, linked only for a role that opens Sandboxes",
       %{
         conn: conn,
         scope: %{user: user},
         task: task,
         project: project
       } do
    {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)
    {:ok, engineer} = Roles.update_role(system_scope(), engineer, %{reserved_cpus: 2})

    # Git is only ever asked through Rail.Git, so the worktree is a directory, on a branch git cannot read.
    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer, worktree_path: worktree})

    stub(Git, :load_branch_history, fn _task, _rounds ->
      %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
    end)

    stub(Git, :load_diff, fn _scope, _task, _filter, _previous -> {:ok, []} end)
    stub(Git, :branch_fingerprint, fn _worktree_path -> nil end)
    stub(Git, :worktree_dirty?, fn _worktree_path -> false end)

    now = DateTime.utc_now()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: engineer.id, status: :waiting_for_resources, started_at: now})

    Repo.insert!(%OsProcess{
      run_id: run.id,
      task_id: task.id,
      stream_path: "/dev/null",
      status: :waiting_for_resources,
      started_at: now,
      queued_at: now,
      reserved_cpus: 2
    })

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "[data-qa='task_status_chip']", "Implement waiting for resources")
    assert has_element?(view, "#task-line[href='/sandboxes']", "1st in line for 2 CPUs")

    {:ok, _user} = Users.update_user(system_scope(), user, %{role: :tester})
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "span#task-line", "1st in line for 2 CPUs")
    refute has_element?(view, "a[href='/sandboxes']")
  end

  test "a stage waiting for usage says when it starts, reads apart from a sandbox wait, and starts on its own", %{
    conn: conn,
    task: task,
    project: project
  } do
    model = "claude-task-usage-#{System.unique_integer([:positive])}"
    {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)
    {:ok, engineer} = Roles.update_role(system_scope(), engineer, %{model: model})

    # Git is only ever asked through Rail.Git, so the worktree is a directory, on a branch git cannot read.
    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer, worktree_path: worktree})

    stub(Git, :load_branch_history, fn _task, _rounds ->
      %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
    end)

    stub(Git, :load_diff, fn _scope, _task, _filter, _previous -> {:ok, []} end)
    stub(Git, :branch_fingerprint, fn _worktree_path -> nil end)
    stub(Git, :worktree_dirty?, fn _worktree_path -> false end)

    reset = DateTime.utc_now() |> DateTime.shift(hour: 2) |> DateTime.truncate(:second)

    {:ok, account} =
      Tools.create_backend(system_scope(), %{
        name: :claude,
        label: "work",
        executable_path: "/usr/bin/true",
        models: [%{id: model}]
      })

    # Its 5-hour window is spent until `reset`.
    session = %{"label" => "Session", "remaining_percent" => 0.0, "resets_at" => DateTime.to_iso8601(reset)}

    account =
      account
      |> Backend.usage_changeset(%{
        name: :claude,
        status: :ready,
        usage: [%{name: "Session", details: %{"windows" => [session]}}]
      })
      |> Repo.update!()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: engineer.id, status: :starting, started_at: DateTime.utc_now()})

    assert {:ok, %OsProcess{id: waiting_id, status: :waiting_for_usage}} = Tools.start_os_process(run, ["2"])

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "[data-qa='task_status_chip']", "Implement waiting for usage")
    assert has_element?(view, "#task-usage-starts", "· starts")
    assert has_element?(view, "#task-usage-starts-at[data-at='#{DateTime.to_iso8601(reset)}']")
    refute has_element?(view, "#task-line")

    # The reset passes, and the job starts the turn with nobody on the page doing anything.
    account
    |> Backend.usage_changeset(%{name: :claude, status: :ready, usage: []})
    |> Repo.update!()

    stub(Tools, :spawn_os_process, fn _executable, _args, _opts -> {:ok, nil, 4270} end)
    stub(Rail.Tools.FollowerSupervisor, :start_follower, fn _os_process, _opts -> {:ok, self()} end)
    assert {:ok, %OsProcess{status: :running}} = Tools.start_after_usage_reset(waiting_id)

    eventually(fn ->
      assert has_element?(view, "[data-qa='task_status_chip']", "Implement running")
    end)
  end

  # Only the run taking messages has a composer, and so a Stop: at Plan, Plan's.
  test "stopping a stage waiting for usage clears its header without a reload", %{
    conn: conn,
    task: task,
    role: role
  } do
    model = "claude-task-usage-stop-#{System.unique_integer([:positive])}"
    {:ok, role} = Roles.update_role(system_scope(), role, %{model: model})
    reset = DateTime.utc_now() |> DateTime.shift(hour: 2) |> DateTime.truncate(:second)

    {:ok, account} =
      Tools.create_backend(system_scope(), %{name: :claude, executable_path: "/usr/bin/true", models: [%{id: model}]})

    session = %{"label" => "Session", "remaining_percent" => 0.0, "resets_at" => DateTime.to_iso8601(reset)}

    account
    |> Backend.usage_changeset(%{
      name: :claude,
      status: :ready,
      usage: [%{name: "Session", details: %{"windows" => [session]}}]
    })
    |> Repo.update!()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :starting, started_at: DateTime.utc_now()})

    assert {:ok, %OsProcess{status: :waiting_for_usage}} = Tools.start_os_process(run, ["2"])

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    assert has_element?(view, "[data-qa='task_status_chip']", "waiting for usage")

    view |> element("#usage-banner [data-qa='stop-run']") |> render_click()

    refute has_element?(view, "[data-qa='task_status_chip']", "waiting for usage")
    refute has_element?(view, "#task-usage-starts")
  end

  test "a stage whose turn has just stopped waiting for usage names no start time", %{
    conn: conn,
    task: task,
    project: project
  } do
    {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)

    # Git is only ever asked through Rail.Git, so the worktree is a directory, on a branch git cannot read.
    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer, worktree_path: worktree})

    stub(Git, :load_branch_history, fn _task, _rounds ->
      %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
    end)

    stub(Git, :load_diff, fn _scope, _task, _filter, _previous -> {:ok, []} end)
    stub(Git, :branch_fingerprint, fn _worktree_path -> nil end)
    stub(Git, :worktree_dirty?, fn _worktree_path -> false end)

    {:ok, _run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: engineer.id,
        status: :waiting_for_usage,
        started_at: DateTime.utc_now()
      })

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "[data-qa='task_status_chip']", "Implement waiting for usage")
    refute has_element?(view, "#task-usage-starts")
  end

  test "a resumed conversation waiting on its own account can be stopped from its card, and never starts", %{
    conn: conn,
    task: task,
    project: project
  } do
    model = "claude-task-pinned-#{System.unique_integer([:positive])}"
    {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)
    {:ok, engineer} = Roles.update_role(system_scope(), engineer, %{model: model})

    # Git is only ever asked through Rail.Git, so the worktree is a directory, on a branch git cannot read.
    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer, worktree_path: worktree})

    stub(Git, :load_branch_history, fn _task, _rounds ->
      %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
    end)

    {:ok, work} =
      Tools.create_backend(system_scope(), %{
        name: :claude,
        label: "work",
        executable_path: "/usr/bin/true",
        models: [%{id: model}]
      })

    weekly = %{
      "label" => "Weekly",
      "remaining_percent" => 0.0,
      "resets_at" => DateTime.to_iso8601(DateTime.shift(DateTime.utc_now(), day: 1))
    }

    work
    |> Backend.usage_changeset(%{
      name: :claude,
      status: :ready,
      usage: [%{name: "Weekly", details: %{"windows" => [weekly]}}]
    })
    |> Repo.update!()

    now = DateTime.utc_now()

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: engineer.id,
        status: :waiting_for_usage,
        conversation_id: "conv_pinned",
        started_at: now
      })

    waiting =
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: task.id,
        backend_id: work.id,
        stream_path: "/dev/null",
        status: :waiting_for_usage,
        started_at: now,
        queued_at: now,
        launch: Jason.encode!(%{"argv" => ["2"], "token" => "tok"})
      })

    Pipeline.append_run_events(run.id, waiting.id, ["[rail] This conversation lives on Claude Code · work."])

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan&agent=engineer")
    assert has_element?(view, "#usage-wait-card", "This conversation lives on the work account")

    view |> element("#usage-wait-stop") |> render_click()

    assert %OsProcess{status: :finished, ended_reason: :stopped} = Repo.get!(OsProcess, waiting.id)
    assert %Run{status: :finished} = Repo.get!(Run, run.id)
    refute has_element?(view, "#usage-wait-card")
    assert {:error, :not_waiting} = Tools.start_after_usage_reset(waiting.id)
  end

  test "the header of a merged task says it merged", %{conn: conn, task: task} do
    {:ok, task} = Pipeline.update_task(task, %{stage: :merged, merged_at: DateTime.utc_now()})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "[data-qa='task_status_chip']", "Merged")
    refute has_element?(view, "[data-qa='task_status_chip']", "Queued")
  end

  test "an unassigned issue is claimed from the task page", %{conn: conn, task: task, scope: scope} do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    view |> element("#claim-task") |> render_click()

    refute has_element?(view, "#claim-task")
    assert Repo.get!(Issue, task.issue_id).owner_user_id == scope.user.id
  end

  test "a person who started an issue finds themselves its owner, with no Claim", %{
    conn: conn,
    project: project,
    scope: scope
  } do
    issue =
      %Issue{}
      |> Issue.tracker_changeset(%{
        project_id: project.id,
        identifier: "TLV-20",
        title: "Started from its issue page",
        state: :todo
      })
      |> Repo.insert!()

    expect(Git, :get_or_create_worktree, fn _project, task -> {:ok, task.worktree_path} end)
    expect(Tools, :start_os_process, fn %Run{} = run, _argv -> {:ok, %OsProcess{task_id: run.task_id, run: run}} end)

    {:ok, %Task{id: task_id}} = Pipeline.start_task(scope, issue)

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task_id}")

    refute has_element?(view, "#claim-task")
  end

  test "claiming an issue somebody claimed since the page loaded says so", %{conn: conn, task: task, issue: issue} do
    {:ok, rival} =
      Users.register_oauth_user(%{github_id: "gh_task_rival", login: "task_rival", email: "task_rival@example.com"})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    {:ok, _claimed} = Issues.update_issue(issue, %{owner_user_id: rival.id})

    view |> element("#claim-task") |> render_click()

    assert has_element?(view, "#flash-error", "Somebody else claimed this issue first")
    refute has_element?(view, "#claim-task")
  end

  test "claiming without GitHub connected says where to connect it", %{conn: conn, task: task} do
    stub(Issues, :claim_issue, fn _scope, _issue -> {:error, :github_not_linked} end)
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    view |> element("#claim-task") |> render_click()

    assert has_element?(view, "#flash-error", "Connect GitHub in Connected accounts before claiming an issue")
  end

  test "someone who disconnected GitHub is sent to connect it rather than shown the task", %{
    conn: conn,
    scope: scope,
    task: task
  } do
    {:ok, _user} = Users.unlink_github(scope)

    assert {:error,
            {:redirect,
             %{to: "/settings/connected-accounts", flash: %{"error" => "Connect GitHub to work on issues and tasks."}}}} =
             live(conn, ~p"/tasks/#{task.id}")
  end

  test "an open task page sends its person to connect GitHub once they disconnect it, and no one else's change does", %{
    conn: conn,
    scope: scope,
    task: task
  } do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    send(view.pid, {:users_changed, "usr_someone_else"})
    send(view.pid, {:users_changed, scope.user.id})
    assert render(view) =~ "Task Live Issue"

    {:ok, _user} = Users.unlink_github(scope)
    assert_redirect(view, "/settings/connected-accounts")
  end

  test "a run that recorded an error shows it", %{conn: conn, task: task, run: run} do
    {:ok, _failed} = Pipeline.update_run(run, %{error: "The agent gave up."})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "[data-qa='task_error_card']", "The agent gave up.")
  end

  test "the Plan item hosts the conversation of the run taking messages beside it", %{
    conn: conn,
    task: task,
    role: role
  } do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    assert has_element?(view, "#plan-chat [data-qa='conversation-tab']")
    assert has_element?(view, "#plan-chat #conversation-role-#{role.id}")
  end

  test "a run with no conversation refuses a message", %{conn: conn, task: task, run: run} do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    view |> element("#chat-composer-form") |> render_submit(%{"message" => "Hello?"})

    assert %Run{pending_chat: nil} = Repo.reload!(run)
  end

  # The migration leaves every task it moved to Review on a stopped review run with no conversation.
  test "a review agent run with no conversation is retried by entering Review again", %{
    conn: conn,
    task: task,
    project: project
  } do
    {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
    {:ok, task} = Pipeline.update_task(task, %{stage: :review})

    {:ok, stopped} =
      Pipeline.create_run(%{task_id: task.id, role_id: lead.id, status: :finished, started_at: DateTime.utc_now()})

    stub(Git, :get_or_create_worktree, fn _project, _task -> {:ok, task.worktree_path} end)

    expect(Tools, :start_os_process, fn spawned, argv ->
      refute "--agents" in argv
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    view |> element("#retry-run") |> render_click()

    assert %Run{status: :running, error: nil} = Repo.reload!(stopped)
    assert %Task{stage: :review} = Repo.reload!(task)
  end

  test "Retry on a page whose task was deleted underneath it enters no stage and creates no run", %{
    conn: conn,
    task: %Task{id: task_id} = task,
    project: project
  } do
    {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
    {:ok, task} = Pipeline.update_task(task, %{stage: :review})

    {:ok, _stopped} =
      Pipeline.create_run(%{task_id: task_id, role_id: lead.id, status: :finished, started_at: DateTime.utc_now()})

    reject(Tools, :start_os_process, 2)

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task_id}?item=plan")

    Repo.delete_all(from(r in Run, where: r.task_id == ^task_id))
    Repo.delete!(task)

    view |> element("#retry-run") |> render_click()

    assert Repo.all(from(r in Run, where: r.task_id == ^task_id)) == []
  end

  test "a question's options, tabs and draft all feed the answer", %{conn: conn, task: task, run: run} do
    {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
    blocked = Repo.preload(blocked, task: :issue)

    Repo.insert!(%Question{
      task_id: blocked.task_id,
      run_id: blocked.id,
      prompt: "Which database?",
      options: ["Postgres", "MySQL"]
    })

    Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which region?"})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    view |> element("#question-option-1") |> render_click()
    assert has_element?(view, "#answer-textarea", "MySQL")

    view |> form("#answer-question-form", %{"answer" => "Half typed"}) |> render_change()
    assert has_element?(view, "#answer-textarea", "Half typed")

    view |> element("#question-tab-1") |> render_click()
    assert has_element?(view, "#question-prompt", "Which region?")
  end

  test "working in the question card does not read the ticket again", %{conn: conn, task: task, run: run} do
    {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
    blocked = Repo.preload(blocked, task: :issue)

    Repo.insert!(%Question{
      task_id: blocked.task_id,
      run_id: blocked.id,
      prompt: "Which database?",
      options: ["Postgres", "MySQL"]
    })

    Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which region?"})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    reject(&Pipeline.read_plan/1)

    for typed <- ["P", "Po", "Postgres", "Postgres, on the managed plan"] do
      view |> form("#answer-question-form", %{"answer" => typed}) |> render_change()
      assert has_element?(view, "#answer-textarea", typed)
    end

    view |> element("#question-option-1") |> render_click()
    assert has_element?(view, "#question-option-1.bg-blue-100")

    view |> element("#question-tab-1") |> render_click()
    assert has_element?(view, "#question-prompt", "Which region?")
  end

  test "an answer saved straight after typing is the text submitted, to its last character", %{
    conn: conn,
    task: task,
    run: run
  } do
    {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
    blocked = Repo.preload(blocked, task: :issue)

    question = Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which database?"})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    view |> form("#answer-question-form", %{"answer" => "Post"}) |> render_change()
    view |> form("#answer-question-form", %{"answer" => "Postgres 1"}) |> render_change()
    view |> form("#answer-question-form", %{"answer" => "Postgres 16"}) |> render_submit()

    assert {:ok, %{status: :answered, answer: "Postgres 16"}} = Pipeline.get_question(question.id)
  end

  test "a picked chip stays in step with the text under it", %{conn: conn, task: task, run: run} do
    {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
    blocked = Repo.preload(blocked, task: :issue)

    Repo.insert!(%Question{
      task_id: blocked.task_id,
      run_id: blocked.id,
      prompt: "Which database?",
      options: ["Postgres", "MySQL"]
    })

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    view |> element("#question-option-0") |> render_click()
    assert has_element?(view, "#question-option-0.bg-blue-100")
    refute has_element?(view, "#question-option-1.bg-blue-100")

    view |> form("#answer-question-form", %{"answer" => "Postgres, but"}) |> render_change()
    refute has_element?(view, "#question-option-0.bg-blue-100")

    view |> form("#answer-question-form", %{"answer" => "Postgres"}) |> render_change()
    assert has_element?(view, "#question-option-0.bg-blue-100")
  end

  test "a blocked run's questions are answered here and sent as one round", %{
    conn: conn,
    task: task,
    run: run
  } do
    {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
    blocked = Repo.preload(blocked, task: :issue)

    Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which database?"})
    Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which region?"})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    assert has_element?(view, "[data-qa='question-card']", "Which database?")

    view |> form("#answer-question-form", %{"answer" => "Postgres"}) |> render_submit()
    refute has_element?(view, "#send-answers-button")
    view |> form("#answer-question-form", %{"answer" => "eu-west-1"}) |> render_submit()

    # Nothing reaches the agent until the whole round is answered and sent.
    assert %Run{pending_answer: nil} = Repo.reload!(run)

    view |> element("#send-answers-button") |> render_click()

    assert [] = Pipeline.list_questions(task, status: :pending)
  end

  test "a question its run moved on from is still answered here and sent", %{conn: conn, task: task, run: run} do
    parked = Repo.preload(run, task: :issue)
    question = Repo.insert!(%Question{task_id: parked.task_id, run_id: parked.id, prompt: "Rebase onto main?"})

    # Updating the branch resumes the run without anyone answering what it asked.
    {:ok, _resumed} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    assert has_element?(view, "[data-qa='question-card']", "Rebase onto main?")

    view |> form("#answer-question-form", %{"answer" => "Yes"}) |> render_submit()
    view |> element("#send-answers-button") |> render_click()

    assert {:ok, %{status: :answered, delivered_at: %DateTime{}}} = Pipeline.get_question(question.id)
  end

  test "a question can be dismissed instead of answered", %{conn: conn, task: task, run: run} do
    {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
    blocked = Repo.preload(blocked, task: :issue)

    question = Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which database?"})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    view |> element("#dismiss-question-button") |> render_click()

    assert {:ok, %{status: :dismissed}} = Pipeline.get_question(question.id)
  end

  test "a blank answer is not recorded", %{conn: conn, task: task, run: run} do
    {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
    blocked = Repo.preload(blocked, task: :issue)

    question = Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which database?"})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    view |> form("#answer-question-form", %{"answer" => "   "}) |> render_submit()

    assert {:ok, %{status: :pending}} = Pipeline.get_question(question.id)
  end

  # The ids come back from the browser, so a page drawn before a question went away can still name it.
  test "a question that is gone is neither answered nor dismissed", %{conn: conn, task: task, run: run} do
    {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
    blocked = Repo.preload(blocked, task: :issue)

    question = Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which database?"})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    view
    |> element("#answer-question-form")
    |> render_submit(%{"question_id" => "qst_gone", "answer" => "Postgres"})

    view |> element("#dismiss-question-button") |> render_click(%{"question_id" => "qst_gone"})
    view |> element("#question-tab-0") |> render_click(%{"question_id" => "qst_gone"})

    assert has_element?(view, "#question-prompt", "Which database?")
    assert {:ok, %{status: :pending}} = Pipeline.get_question(question.id)
  end

  test "a round sent from another tab leaves this one", %{conn: conn, task: task, run: run} do
    {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})

    question = Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which database?"})

    {:ok, _answered} = Pipeline.answer_question(system_scope(), question, "Postgres")

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    view |> form("#answer-question-form", %{"answer" => "Sqlite"}) |> render_change()

    # A run with no conversation to resume takes the round without a word on its topic.
    _sent = Pipeline.send_answers(system_scope(), Repo.reload!(run))

    refute has_element?(view, "[data-qa='question-card']")
  end

  describe "a round of three questions" do
    setup %{run: run} do
      {:ok, blocked} =
        Pipeline.update_run(run, %{
          status: :blocked_on_input,
          stage_outcome: :in_progress,
          conversation_id: "sess_round"
        })

      blocked = Repo.preload(blocked, task: :issue)

      first =
        Repo.insert!(%Question{
          task_id: blocked.task_id,
          run_id: blocked.id,
          prompt: "Which database?",
          options: ["Postgres", "MySQL"]
        })

      second = Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which region?"})
      third = Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Who reviews it?"})

      # A sent round resumes the conversation in the background, from the task's worktree.
      stub(Git, :get_or_create_worktree, fn _project, task -> {:ok, task.worktree_path} end)

      %{questions: [first, second, third]}
    end

    test "a saved answer keeps its tab, marked answered, and the card moves on", %{conn: conn, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> form("#answer-question-form", %{"answer" => "Postgres"}) |> render_submit()

      assert has_element?(view, "#question-tabs #question-tab-2[role='tab']")
      refute has_element?(view, "#question-tabs #question-tab-3")
      assert has_element?(view, "#question-tab-0[aria-label='Question 1, answered']")
      assert has_element?(view, "#question-tab-1[aria-selected='true']")
      refute has_element?(view, "#send-answers-button")

      view |> element("#question-tab-0") |> render_click()

      assert has_element?(view, "#answer-textarea", "Postgres")
    end

    test "a picture pasted into the answer box is saved as the answer and goes back with the round", %{
      conn: conn,
      task: task,
      run: run
    } do
      on_exit(fn -> File.rm_rf(task.scratch_path) end)
      test = self()

      expect(Tools, :start_os_process, fn spawned, _argv ->
        send(test, :resumed)
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      picture =
        file_input(view, "#answer-question-form", :answer_images, [%{name: "db.png", content: "PNG", type: "image/png"}])

      render_upload(picture, "db.png")
      assert has_element?(view, "#answer-attachments [data-qa='image-chip'][title='db.png']")

      view |> form("#answer-question-form", %{"answer" => ""}) |> render_submit()
      assert has_element?(view, "#question-tab-0[aria-label='Question 1, answered']")
      refute has_element?(view, "#answer-attachments")

      [%Question{images: [file]}] = Repo.all(from q in Question, where: q.run_id == ^run.id and q.status == :answered)
      assert File.read!(Path.join([task.scratch_path, "attachments", file])) == "PNG"

      view |> element("#question-tab-0") |> render_click()
      assert has_element?(view, "#answer-held-#{String.replace(file, ".", "\\.")}")

      view |> element("#question-tab-1") |> render_click()
      view |> form("#answer-question-form", %{"answer" => "eu-west-1"}) |> render_submit()
      view |> form("#answer-question-form", %{"answer" => "Sam"}) |> render_submit()
      view |> element("#send-answers-button") |> render_click()
      assert_receive :resumed

      assert has_element?(view, "[data-qa='answers-card-images'] a[href='/tasks/#{task.id}/attachments/#{file}']")
    end

    test "the answer box refuses a file that is not a picture, and a picture can be taken back out", %{
      conn: conn,
      task: task,
      run: run
    } do
      on_exit(fn -> File.rm_rf(task.scratch_path) end)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      form = "#answer-question-form"

      view
      |> file_input(form, :answer_images, [%{name: "notes.txt", content: "t", type: "text/plain"}])
      |> preflight_upload()

      view |> element(form) |> render_change(%{"_target" => ["answer_images"]})
      assert has_element?(view, "#answer-image-error", "notes.txt is not a PNG, JPEG, GIF or WebP picture.")
      refute has_element?(view, "#answer-attachments")

      first = file_input(view, form, :answer_images, [%{name: "a.png", content: "A", type: "image/png"}])
      render_upload(first, "a.png")
      view |> element("#answer-attachments [data-qa='image-chip-remove']") |> render_click()
      refute has_element?(view, "#answer-attachments")
      refute has_element?(view, "#answer-image-error")

      second = file_input(view, form, :answer_images, [%{name: "b.png", content: "B", type: "image/png"}])
      render_upload(second, "b.png")
      view |> form(form, %{"answer" => "Postgres"}) |> render_submit()
      view |> element("#question-tab-0") |> render_click()

      view |> element("#answer-attachments [data-qa='image-chip-remove']") |> render_click()
      refute has_element?(view, "#answer-attachments")
      view |> form(form, %{"answer" => "Postgres"}) |> render_submit()

      assert [%Question{answer: "Postgres", images: []}] =
               Repo.all(from q in Question, where: q.run_id == ^run.id and q.status == :answered)
    end

    test "a replaced answer is the one that goes back", %{conn: conn, task: task, run: run} do
      test = self()

      expect(Tools, :start_os_process, fn spawned, _argv ->
        send(test, :resumed)
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> form("#answer-question-form", %{"answer" => "Postgres"}) |> render_submit()
      view |> form("#answer-question-form", %{"answer" => "eu-west-1"}) |> render_submit()
      view |> form("#answer-question-form", %{"answer" => "Sam"}) |> render_submit()

      view |> element("#question-tab-0") |> render_click()
      assert has_element?(view, "#answer-textarea", "Postgres")

      view |> form("#answer-question-form", %{"answer" => "Sqlite"}) |> render_submit()
      assert has_element?(view, "#question-tab-0[aria-selected='true']")
      assert has_element?(view, "#answer-textarea", "Sqlite")

      view |> element("#send-answers-button") |> render_click()
      assert_receive :resumed

      lines = run |> Pipeline.list_run_events() |> Enum.map_join("\n", & &1.line)
      assert lines =~ "The answer is: Sqlite"
      refute lines =~ "Postgres"
    end

    test "a reload opens the card on the next question still open, not an answered first one", %{
      conn: conn,
      task: task,
      questions: [first, second, _third]
    } do
      {:ok, _answered} = Pipeline.answer_question(system_scope(), first, "Postgres")

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      assert has_element?(view, "#question-tab-1[aria-selected='true']")
      assert has_element?(view, "#question-prompt", "Which region?")
      refute has_element?(view, "#answer-textarea", "Postgres")

      view |> form("#answer-question-form", %{"answer" => "eu-west-1"}) |> render_submit()

      assert {:ok, %{status: :answered, answer: "Postgres"}} = Pipeline.get_question(first.id)
      assert {:ok, %{status: :answered, answer: "eu-west-1"}} = Pipeline.get_question(second.id)
    end

    test "a reload with every question answered opens the card on the first", %{
      conn: conn,
      task: task,
      questions: questions
    } do
      for {question, answer} <- Enum.zip(questions, ["Postgres", "eu-west-1", "Sam"]),
          do: {:ok, _answered} = Pipeline.answer_question(system_scope(), question, answer)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      assert has_element?(view, "#question-tab-0[aria-selected='true']")
      assert has_element?(view, "#answer-textarea", "Postgres")
    end

    test "answering every question keeps the card up and sends nothing until asked", %{
      conn: conn,
      task: task,
      run: run
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> form("#answer-question-form", %{"answer" => "Postgres"}) |> render_submit()
      view |> form("#answer-question-form", %{"answer" => "eu-west-1"}) |> render_submit()
      view |> form("#answer-question-form", %{"answer" => "Sam"}) |> render_submit()

      assert has_element?(view, "#question-tab-0[aria-label='Question 1, answered']")
      assert has_element?(view, "#question-tab-1[aria-label='Question 2, answered']")
      assert has_element?(view, "#question-tab-2[aria-label='Question 3, answered']")
      assert has_element?(view, "#question-tab-2[aria-selected='true']")
      assert has_element?(view, "#answer-textarea", "Sam")
      assert has_element?(view, "#send-answers-button")

      assert %Run{pending_chat: nil} = Repo.reload!(run)
      assert Pipeline.list_run_events(run) == []
    end

    test "a dismissed question stays on the card and can be answered instead", %{
      conn: conn,
      task: task,
      questions: [first | _rest]
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> element("#dismiss-question-button") |> render_click()

      assert has_element?(view, "#question-tab-0[aria-label='Question 1, dismissed']")

      view |> element("#question-tab-0") |> render_click()
      assert has_element?(view, "#question-meta", "Dismissed")
      refute has_element?(view, "#dismiss-question-button")

      view |> form("#answer-question-form", %{"answer" => "Postgres"}) |> render_submit()

      assert {:ok, %{status: :answered, answer: "Postgres"}} = Pipeline.get_question(first.id)
      assert has_element?(view, "#question-tab-0[aria-label='Question 1, answered']")
    end

    test "a sent round leaves the card", %{conn: conn, task: task, questions: questions} do
      test = self()

      expect(Tools, :start_os_process, fn spawned, _argv ->
        send(test, :resumed)
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> form("#answer-question-form", %{"answer" => "Postgres"}) |> render_submit()
      view |> form("#answer-question-form", %{"answer" => "eu-west-1"}) |> render_submit()
      view |> form("#answer-question-form", %{"answer" => "Sam"}) |> render_submit()
      view |> element("#send-answers-button") |> render_click()
      assert_receive :resumed

      refute has_element?(view, "[data-qa='question-card']")
      assert has_element?(view, "#composer-root")

      for question <- questions do
        assert {:ok, %{status: :answered, delivered_at: %DateTime{}}} = Pipeline.get_question(question.id)
      end
    end

    test "dismissing every question closes the round without a message", %{conn: conn, task: task, run: run} do
      reject(&Tools.start_os_process/2)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> element("#dismiss-question-button") |> render_click()
      view |> element("#dismiss-question-button") |> render_click()
      view |> element("#dismiss-question-button") |> render_click()

      refute has_element?(view, "#send-answers-button")

      view |> element("#dismiss-questions-button") |> render_click()

      refute has_element?(view, "[data-qa='question-card']")
      assert has_element?(view, "#composer-root")
      assert has_element?(view, "[data-qa='rail-event']", "Questions dismissed. Nothing was sent to")
      assert %Run{status: :finished, pending_chat: nil} = Repo.reload!(run)
    end

    test "opening another chip drops an unsaved edit and keeps the saved answer", %{
      conn: conn,
      task: task,
      questions: [first | _rest]
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> form("#answer-question-form", %{"answer" => "Postgres"}) |> render_submit()
      view |> element("#question-tab-0") |> render_click()
      view |> form("#answer-question-form", %{"answer" => "Half typed"}) |> render_change()
      view |> element("#question-tab-1") |> render_click()
      view |> element("#question-tab-0") |> render_click()

      assert has_element?(view, "#answer-textarea", "Postgres")
      assert {:ok, %{answer: "Postgres"}} = Pipeline.get_question(first.id)
    end

    test "an edit left unsaved in the box holds the round back until it is saved", %{conn: conn, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> form("#answer-question-form", %{"answer" => "Postgres"}) |> render_submit()
      view |> form("#answer-question-form", %{"answer" => "eu-west-1"}) |> render_submit()
      view |> form("#answer-question-form", %{"answer" => "Sam"}) |> render_submit()

      view |> element("#question-tab-0") |> render_click()
      view |> form("#answer-question-form", %{"answer" => "Sqlite"}) |> render_change()

      refute has_element?(view, "#send-answers-button")

      view |> form("#answer-question-form", %{"answer" => "Sqlite"}) |> render_submit()

      assert has_element?(view, "#send-answers-button")
    end

    test "a round dismissed from another tab leaves this one", %{conn: conn, task: task, run: run} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> element("#dismiss-question-button") |> render_click()
      view |> element("#dismiss-question-button") |> render_click()
      view |> element("#dismiss-question-button") |> render_click()
      assert has_element?(view, "[data-qa='question-card']")

      {:ok, _closed} = run |> Repo.reload!() |> Repo.preload(:role) |> Pipeline.dismiss_round()

      refute has_element?(view, "[data-qa='question-card']")
      assert has_element?(view, "#composer-root")
    end

    # The card shares the sidebar with the conversation, and the browser keeps the
    # reader's place there only while nothing the card does reaches the messages.
    test "using the card leaves the conversation as it was", %{conn: conn, task: task, run: run} do
      Pipeline.append_run_events(run.id, nil, [
        "[human] Where were we?",
        "[tool] Read lib/rail/repo.ex",
        "The schema needs a new column."
      ])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      conversation = view |> element("#chat-messages") |> render()
      assert conversation =~ "The schema needs a new column."

      view |> element("#question-option-1") |> render_click()
      assert view |> element("#chat-messages") |> render() == conversation

      view |> form("#answer-question-form", %{"answer" => "MySQL"}) |> render_submit()
      assert view |> element("#chat-messages") |> render() == conversation

      view |> element("#dismiss-question-button") |> render_click()
      assert view |> element("#chat-messages") |> render() == conversation

      view |> element("#question-tab-0") |> render_click()
      assert view |> element("#chat-messages") |> render() == conversation

      view |> form("#answer-question-form", %{"answer" => "Half typed"}) |> render_change()
      assert view |> element("#chat-messages") |> render() == conversation
    end

    test "the card hides with the composer while the raw log shows, keeping what was typed", %{
      conn: conn,
      task: task,
      run: run
    } do
      Pipeline.append_run_events(run.id, nil, ["The schema needs a new column."])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      view |> form("#answer-question-form", %{"answer" => "Half typed"}) |> render_change()
      view |> element("#toggle-raw-log") |> render_click()

      assert view |> element("#raw-log-container") |> render() =~ "The schema needs a new column."
      assert has_element?(view, "[data-qa='question-card'][hidden]")
      refute has_element?(view, "#composer-root")

      view |> element("#toggle-raw-log") |> render_click()
      assert has_element?(view, "#answer-textarea", "Half typed")
    end

    test "a round sent from another tab adds its lines after the ones being read", %{
      conn: conn,
      task: task,
      run: run,
      questions: questions
    } do
      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

      Pipeline.append_run_events(run.id, nil, [
        "[human] Where were we?",
        "[tool] Read lib/rail/repo.ex",
        "The schema needs a new column."
      ])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      earlier =
        view |> render() |> Floki.parse_fragment!() |> Floki.find("#chat-messages > *") |> Enum.map(&Floki.raw_html/1)

      assert length(earlier) == 3

      for question <- questions, do: {:ok, _answered} = Pipeline.answer_question(system_scope(), question, "Postgres")
      _sent = run |> Repo.reload!() |> Repo.preload(:role) |> then(&Pipeline.send_answers(system_scope(), &1))
      Pipeline.append_run_events(run.id, nil, ["[tool] Edit lib/rail/repo.ex", "Carrying on with Postgres."])

      _settled = render(view)
      assert has_element?(view, "[data-qa='role-bubble']", "Carrying on with Postgres.")

      {held, added} =
        view
        |> render()
        |> Floki.parse_fragment!()
        |> Floki.find("#chat-messages > *")
        |> Enum.split(length(earlier))

      assert Enum.map(held, &Floki.raw_html/1) == earlier
      assert Floki.attribute(added, "data-qa") == ["answers-card", "activity-tile", "role-bubble"]
    end

    test "answers sent from one view show as an answers card in another without a reload", %{conn: conn, task: task} do
      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

      assert {:ok, sender, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      assert {:ok, other, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      sender |> form("#answer-question-form", %{"answer" => "Postgres"}) |> render_submit()
      sender |> form("#answer-question-form", %{"answer" => "eu-west-1"}) |> render_submit()
      sender |> element("#dismiss-question-button") |> render_click()
      sender |> element("#send-answers-button") |> render_click()

      assert has_element?(other, "[data-qa='answers-card'][data-from='person']")
      assert has_element?(other, "[data-qa='answers-card-item']", "eu-west-1")
      assert has_element?(other, "[data-qa='answers-card-dismissed']")
      refute has_element?(other, "[data-qa='question-card']")
    end

    test "saving an answer the round already sent says so", %{conn: conn, task: task, questions: [first | _rest]} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> form("#answer-question-form", %{"answer" => "Postgres"}) |> render_submit()
      view |> element("#question-tab-0") |> render_click()

      # Sent somewhere this page never heard about.
      {:ok, _sent} = first |> Repo.reload!() |> Question.changeset(%{delivered_at: DateTime.utc_now()}) |> Repo.update()

      view |> form("#answer-question-form", %{"answer" => "Sqlite"}) |> render_submit()

      assert has_element?(view, "#flash-error", "This round was already sent, so its answers can no longer be changed.")
      assert {:ok, %{answer: "Postgres"}} = Pipeline.get_question(first.id)
    end
  end

  describe "Discard" do
    setup %{run: run} do
      {:ok, running} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})
      %{running: running}
    end

    test "is offered with no Clean up beside it, and confirming stops the runs, deletes the task and opens the issue", %{
      conn: conn,
      project: %{clone_path: clone_path},
      task: %{worktree_path: worktree_path, worktree_name: branch} = task,
      running: %Run{id: run_id}
    } do
      expect(Git, :delete_remote_branch, fn _project, ^branch -> :ok end)
      expect(Git, :remove_task_checkout, fn %{clone_path: ^clone_path}, %{worktree_path: ^worktree_path} -> :ok end)
      assert File.dir?(task.scratch_path)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#discard-task")
      refute has_element?(view, "#cleanup-task")
      refute has_element?(view, "#discard-dialog")

      view |> element("#discard-task") |> render_click()
      assert has_element?(view, "#discard-dialog[role='dialog']", "Discard TLV-1 and start over?")
      assert has_element?(view, "#discard-runs", "Stops 1 run in progress")
      refute has_element?(view, "#discard-choice-plan")

      view |> element("#confirm-discard") |> render_click()

      assert_redirect(view, ~p"/issues/#{task.issue_id}", 1_000)
      refute File.dir?(task.scratch_path)
      assert {:error, :not_found} = Pipeline.get_task(task.id)
      assert Repo.get(Run, run_id) == nil
    end

    test "is the header's only way to end a task at Plan, Engineer, Review and Finalize", %{conn: conn, task: task} do
      for stage <- [:plan, :engineer, :review, :finalize] do
        {:ok, _moved} = Pipeline.update_task(task, %{stage: stage})

        assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
        assert has_element?(view, "#discard-task")
        refute has_element?(view, "#cleanup-task")
      end
    end

    test "another page open on the task, its dialog open, says the task is gone without a reload", %{
      conn: conn,
      task: task
    } do
      stub(Git, :delete_remote_branch, fn _project, _branch -> :ok end)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, other, _html} = live(conn, ~p"/tasks/#{task.id}")
      other |> element("#discard-task") |> render_click()
      assert has_element?(other, "#discard-dialog")

      view |> element("#discard-task") |> render_click()
      view |> element("#confirm-discard") |> render_click()
      assert_redirect(view, ~p"/issues/#{task.issue_id}", 1_000)

      eventually(fn ->
        assert has_element?(other, "#task-cleaned-up", "This task was discarded or its issue was deleted.")
        refute has_element?(other, "#discard-dialog")
      end)

      # What the stage sent as it last drew can still be on its way.
      send(other.pid, {:watch_browser, nil})
      assert has_element?(other, "#task-cleaned-up")
    end

    test "Cancel, the close button and Escape close the dialog without discarding", %{conn: conn, task: task} do
      reject(&Git.delete_remote_branch/2)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      for close <- [
            fn -> view |> element("#cancel-discard") |> render_click() end,
            fn -> view |> element("#close-discard-dialog") |> render_click() end,
            fn -> view |> element("#discard-dialog-backdrop") |> render_keydown(%{"key" => "Escape"}) end
          ] do
        view |> element("#discard-task") |> render_click()
        assert has_element?(view, "#discard-dialog")
        close.()
        refute has_element?(view, "#discard-dialog")
      end

      assert {:ok, %Task{cleaned_up_at: nil}} = Pipeline.get_task(task.id)
    end

    test "a branch GitHub refuses to delete says so in the dialog, and Discard again finishes the job", %{
      conn: conn,
      task: task
    } do
      expect(Git, :delete_remote_branch, fn _project, _branch -> {:error, "Repository rule violations found"} end)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#discard-task") |> render_click()
      view |> element("#confirm-discard") |> render_click()
      render_async(view, 5_000)

      assert has_element?(
               view,
               "#discard-dialog #discard-error[role='alert']",
               "GitHub refused to delete the branch: Repository rule violations found. The runs are stopped"
             )

      assert has_element?(view, "#discard-runs", "Runs stopped")
      assert has_element?(view, "#confirm-discard", "Discard again")
      assert File.dir?(task.scratch_path)

      expect(Git, :delete_remote_branch, fn _project, _branch -> :ok end)
      view |> element("#confirm-discard") |> render_click()
      assert_redirect(view, ~p"/issues/#{task.issue_id}", 1_000)
    end

    test "a merge in progress says so in the dialog and changes nothing", %{conn: conn, task: task} do
      reject(&Git.delete_remote_branch/2)
      now = DateTime.utc_now()

      {:ok, _merging} =
        Pipeline.update_task(task, %{stage: :finalize, marked_ready_at: now, merge_started_at: now, pr_number: 151})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#discard-task") |> render_click()
      view |> element("#confirm-discard") |> render_click()
      render_async(view, 5_000)

      assert has_element?(view, "#discard-error", "A merge is in progress. Discard once it finishes or fails.")
      assert has_element?(view, "#discard-runs", "Stops 1 run in progress")
    end

    test "a refusal on a task with nothing in progress says no runs were in progress", %{
      conn: conn,
      task: task,
      running: running
    } do
      {:ok, _finished} = Pipeline.update_run(running, %{status: :finished})
      expect(Git, :delete_remote_branch, fn _project, _branch -> {:error, "Repository rule violations found"} end)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#discard-task") |> render_click()
      view |> element("#confirm-discard") |> render_click()
      render_async(view, 5_000)

      assert has_element?(
               view,
               "#discard-error",
               "GitHub refused to delete the branch: Repository rule violations found. " <>
                 "The worktree and ticket are as they were. Discard again to finish."
             )

      refute has_element?(view, "#discard-error", "runs are stopped")
      assert has_element?(view, "#discard-runs", "No runs in progress")

      expect(Pipeline, :discard_task, fn _scope, %Task{} -> {:error, :merging} end)
      view |> element("#confirm-discard") |> render_click()
      render_async(view, 5_000)

      assert has_element?(view, "#discard-error", "A merge is in progress.")
      assert has_element?(view, "#discard-runs", "No runs in progress")
    end

    test "a second click while the first discard is under way does nothing", %{conn: conn, task: task} do
      test_pid = self()

      expect(Git, :delete_remote_branch, fn _project, _branch ->
        send(test_pid, {:deleting, self()})
        receive do: (:go -> :ok)
      end)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#discard-task") |> render_click()
      view |> element("#confirm-discard") |> render_click()
      assert_receive {:deleting, deleting}

      assert has_element?(view, "#confirm-discard[disabled]", "Discarding…")
      render_click(view, "discard", %{})
      render_click(view, "close_discard", %{})
      render_click(view, "pick_discard", %{"choice" => "plan"})
      assert has_element?(view, "#discard-dialog", "Discard TLV-1 and start over?")

      send(deleting, :go)
      assert_redirect(view, ~p"/issues/#{task.issue_id}", 1_000)
    end

    test "each refusal says what happened and what to do", %{conn: conn, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#discard-task") |> render_click()

      for {reason, said} <- [
            {{:branch_not_deleted, {:github_api_error, 404, %{}}},
             "GitHub refused to delete the branch. The runs are stopped; the worktree and ticket are as they were."},
            {{:pull_request_not_closed, {:github_api_error, 422, %{}}},
             "GitHub refused to close the pull request. The runs are stopped; the worktree and ticket are as they were."},
            {:task_busy, "A run was still finishing. Discard again to stop it."},
            {:not_discardable, "This task was already discarded or cleaned up."},
            {:not_found, "Could not discard the task."}
          ] do
        expect(Pipeline, :discard_task, fn _scope, %Task{} -> {:error, reason} end)
        view |> element("#confirm-discard") |> render_click()
        render_async(view, 5_000)

        assert has_element?(view, "#discard-error", said)
      end
    end

    test "a pick of anything but Back to Plan, or one not offered, keeps Start over", %{conn: conn, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#discard-task") |> render_click()

      render_click(view, "pick_discard", %{"choice" => "plan"})
      assert has_element?(view, "#discard-title", "Discard TLV-1 and start over?")
    end

    # Whatever went wrong down there, the reader is told rather than left with a button that stays spinning.
    test "a discard that falls over says so", %{conn: conn, task: task} do
      stub(Git, :delete_remote_branch, fn _project, _branch -> raise "the disk went away" end)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#discard-task") |> render_click()
      view |> element("#confirm-discard") |> render_click()
      render_async(view, 5_000)

      assert has_element?(view, "#discard-error", "Could not discard the task.")
      assert has_element?(view, "#confirm-discard:not([disabled])", "Discard again")
    end
  end

  describe "Back to Plan" do
    setup %{task: task, project: project} do
      {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
      {:ok, task} = Pipeline.update_task(task, %{stage: :review})

      Repo.insert!(%Round{
        task_id: task.id,
        number: 1,
        plan: @plan,
        approved_at: DateTime.utc_now(),
        ticket: %Round.Ticket{title: "Task Live Issue", description: "The ticket."}
      })

      {:ok, _lead_run} =
        Pipeline.create_run(%{task_id: task.id, role_id: lead.id, status: :running, started_at: DateTime.utc_now()})

      stub(Git, :delete_remote_branch, fn _project, _branch -> :ok end)
      stub(Git, :get_or_create_worktree, fn _project, task -> {:ok, task.worktree_path} end)
      %{task: task}
    end

    test "is offered at Review, changes the dialog when picked, and confirming opens the plan", %{
      conn: conn,
      task: %Task{id: task_id} = task
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task_id}")
      view |> element("#discard-task") |> render_click()
      assert has_element?(view, "#discard-choice-discard input[checked]")

      view |> element("#discard-choice-plan input") |> render_click()
      assert has_element?(view, "#discard-title", "Take TLV-1 back to Plan?")
      assert has_element?(view, "#discard-ticket", "Moves TLV-1 back to In Progress")
      assert has_element?(view, "#confirm-discard", "Back to Plan")

      view |> element("#confirm-discard") |> render_click()

      assert_redirect(view, ~p"/tasks/#{task_id}?item=plan", 1_000)
      assert {:ok, %Task{stage: :plan}} = Pipeline.get_task(task_id)
      assert %Issue{state: :in_progress} = Repo.get!(Issue, task.issue_id)
    end

    test "another page open on the task goes to its plan without a reload", %{conn: conn, task: %Task{id: task_id}} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task_id}")
      assert {:ok, other, _html} = live(conn, ~p"/tasks/#{task_id}")

      view |> element("#discard-task") |> render_click()
      view |> element("#discard-choice-plan input") |> render_click()
      view |> element("#confirm-discard") |> render_click()
      assert_redirect(view, ~p"/tasks/#{task_id}?item=plan", 1_000)

      assert_redirect(other, ~p"/tasks/#{task_id}?item=plan", 1_000)
    end

    test "another page open on a custom stage after Plan goes to the plan when the task goes back", %{
      conn: conn,
      scope: scope,
      project: project
    } do
      stages = [
        %IssueStage{stage: :plan},
        %IssueStage{stage: :engineer},
        %IssueStage{stage: :custom, name: "License check", prompt: "Check each license."},
        %IssueStage{stage: :review}
      ]

      {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Dependency updates", stages: stages})
      {:ok, %Task{id: task_id} = task} = Pipeline.create_task(issue, {:custom, "License check"})
      worktree = Path.join(task.scratch_path, "worktree")
      Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
      {:ok, task} = Pipeline.update_task(task, %{worktree_path: worktree})
      on_exit(fn -> File.rm_rf(task.scratch_path) end)

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      stub(Git, :branch_fingerprint, fn _worktree_path -> nil end)

      Repo.insert!(%Round{
        task_id: task_id,
        number: 1,
        plan: @plan,
        approved_at: DateTime.utc_now(),
        ticket: %Round.Ticket{title: "Dependency updates", description: "The ticket."}
      })

      {:ok, role} = Roles.get_custom_stage_role(project.id, "License check")

      {:ok, _checked} =
        Pipeline.create_run(%{task_id: task_id, role_id: role.id, status: :finished, started_at: DateTime.utc_now()})

      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      assert {:ok, other, _html} = live(conn, ~p"/tasks/#{task_id}?item=stage-3")
      assert has_element?(other, "#review-item-stage-3[aria-current='true']")

      assert {:ok, %Task{stage: :plan}} = Pipeline.return_to_plan(scope, task)

      assert_redirect(other, ~p"/tasks/#{task_id}?item=plan", 1_000)
    end

    test "a refusal says so in Back to Plan's own words", %{conn: conn, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#discard-task") |> render_click()
      view |> element("#discard-choice-plan input") |> render_click()

      for {result, said} <- [
            {{:error, :not_discardable}, "This task already went back to Plan, or was discarded or cleaned up."},
            {{:error, {:branch_not_deleted, "Refused"}},
             "GitHub refused to delete the branch: Refused. The runs are stopped; the worktree and ticket are as they " <>
               "were. Click Back to Plan again to finish."},
            {{:error, :task_busy}, "A run was still finishing. Click Back to Plan again to stop it."},
            {{:error, :merging}, "A merge is in progress. Take it back to Plan once it finishes or fails."}
          ] do
        expect(Pipeline, :return_to_plan, fn _scope, %Task{} -> result end)
        view |> element("#confirm-discard") |> render_click()
        render_async(view, 5_000)

        assert has_element?(view, "#discard-error", said)
        assert has_element?(view, "#confirm-discard", "Back to Plan again")
      end

      expect(Pipeline, :return_to_plan, fn _scope, %Task{} -> raise "the disk went away" end)
      view |> element("#confirm-discard") |> render_click()
      render_async(view, 5_000)

      assert has_element?(view, "#discard-error", "Could not take the task back to Plan.")
    end

    test "picking Back to Plan after a refused Start over clears the refusal", %{conn: conn, task: task} do
      expect(Pipeline, :discard_task, fn _scope, %Task{} -> {:error, :task_busy} end)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#discard-task") |> render_click()
      view |> element("#confirm-discard") |> render_click()
      render_async(view, 5_000)

      view |> element("#discard-choice-discard input") |> render_click()
      assert has_element?(view, "#discard-error", "A run was still finishing. Discard again to stop it.")

      view |> element("#discard-choice-plan input") |> render_click()
      refute has_element?(view, "#discard-error")
      assert view |> element("#confirm-discard") |> render() =~ ~r/>\s*Back to Plan\s*</
    end

    test "Back to Plan goes on after the page that started it closes", %{
      conn: conn,
      project: project,
      task: %Task{id: task_id, issue_id: issue_id} = task
    } do
      Process.flag(:trap_exit, true)
      test_pid = self()

      expect(Git, :delete_remote_branch, fn _project, _branch ->
        send(test_pid, {:deleting, self()})
        receive do: (:go -> :ok)
      end)

      Phoenix.PubSub.subscribe(Rail.PubSub, "issues")
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#discard-task") |> render_click()
      view |> element("#discard-choice-plan input") |> render_click()
      view |> element("#confirm-discard") |> render_click()
      assert_receive {:deleting, action}
      # Its last writes land before the test's sandbox goes.
      action_ref = Process.monitor(action)

      # A page killed mid-query takes the test's connection with it, so it reloads after the stops first.
      assert has_element?(view, "#confirm-discard[disabled]", "Going back…")
      Process.exit(view.pid, :kill)
      send(action, :go)

      assert_receive {:issue_changed, ^issue_id}, 5_000
      assert_receive {:DOWN, ^action_ref, :process, ^action, :normal}, 5_000
      {:ok, %{id: plan_role_id}} = Roles.get_role(project_id: project.id, stage: :plan)
      assert {:ok, %Task{stage: :plan}} = Pipeline.get_task(task_id)
      assert [%Run{role_id: ^plan_role_id}] = Repo.all(from(r in Run, where: r.task_id == ^task_id))
    end

    test "a pick of Start over after Back to Plan goes back to it", %{conn: conn, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#discard-task") |> render_click()
      view |> element("#discard-choice-plan input") |> render_click()
      view |> element("#discard-choice-discard input") |> render_click()

      assert has_element?(view, "#discard-title", "Discard TLV-1 and start over?")
    end
  end

  test "a task at Plan offers no Back to Plan", %{conn: conn, task: task} do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#discard-task") |> render_click()

    assert has_element?(view, "#discard-dialog")
    refute has_element?(view, "#discard-choice-plan")
  end

  test "a task that is already gone reads as discarded", %{conn: conn} do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/tsk_missing")

    assert has_element?(view, "#task-cleaned-up", "This task was discarded or its issue was deleted.")
  end

  test "a task in a project the user cannot access reads as missing and shows nothing of it", %{
    conn: conn,
    task: task,
    run: run
  } do
    {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})

    %Question{} = Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which database?"})

    {:ok, outsider} =
      Users.register_oauth_user(%{
        github_id: "gh_task_outsider",
        login: "task_outsider",
        email: "outsider-task-live@example.com"
      })

    {:ok, outsider} = Users.update_user(system_scope(), outsider, %{project_ids: ["prj_other"]})
    conn = log_in_user(conn, outsider)

    assert {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#task-cleaned-up")
    refute html =~ "Task Live Issue"
    refute render(view) =~ "Task Live Issue"

    # Nor its questions, so there is no card to answer them from.
    refute has_element?(view, "[id^='question-card-']")
    refute html =~ "Which database?"
  end

  test "the owner menu offers only admins and the people granted the task's project", %{
    conn: conn,
    task: task,
    project: project
  } do
    person = fn login, attrs ->
      {:ok, user} =
        Users.register_oauth_user(%{
          github_id: "gh_#{login}_task-live",
          login: "#{login}-task-live",
          name: login,
          email: "#{login}-task-live@example.com"
        })

      user |> Ecto.Changeset.change(attrs) |> Repo.update!()
    end

    granted = person.("granted_teammate", %{project_ids: [project.id]})
    elsewhere = person.("elsewhere_teammate", %{project_ids: ["prj_other"]})
    admin = person.("admin_teammate", %{admin: true})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")

    assert has_element?(view, "#issue-assign-#{granted.id}")
    assert has_element?(view, "#issue-assign-#{admin.id}")
    refute has_element?(view, "#issue-assign-#{elsewhere.id}")
  end

  test "the Issue tab changes the owner and posts comments, as the issue page does", %{
    conn: conn,
    task: task,
    project: project
  } do
    {:ok, %{id: teammate_id} = teammate} =
      Users.register_oauth_user(%{github_id: "gh_tab_owner", login: "tab_owner", name: "Paulo Tab", email: "tab@x.io"})

    teammate |> Ecto.Changeset.change(project_ids: [project.id]) |> Repo.update!()

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")

    view |> element("#issue-owner-search-form") |> render_change(%{"q" => "nobody"})
    refute has_element?(view, "#issue-assign-#{teammate_id}")

    view |> element("#issue-owner-search-form") |> render_change(%{"q" => "paulo"})
    view |> element("#issue-assign-#{teammate_id}") |> render_click()

    assert has_element?(view, "#issue-owner", "Paulo Tab")
    assert %Issue{owner_user_id: ^teammate_id} = Repo.get!(Issue, task.issue_id)

    view |> element("#issue-assign-none") |> render_click()
    assert %Issue{owner_user_id: nil} = Repo.get!(Issue, task.issue_id)

    # Someone the menu does not offer cannot be assigned by a crafted event.
    render_click(view, "assign", %{"user_id" => "usr_not_offered"})
    assert %Issue{owner_user_id: nil} = Repo.get!(Issue, task.issue_id)

    view |> element("#issue-comment-form") |> render_change(%{"body" => "draft"})

    view |> element("#issue-comment-form") |> render_submit(%{"body" => "From the task"})

    assert has_element?(view, "#issue-comments", "From the task")
    assert has_element?(view, "#task-page")
  end

  test "the Issue tab's comment and reply boxes each take files through their own upload", %{
    conn: conn,
    task: %Task{issue_id: issue_id} = task
  } do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")

    assert has_element?(
             view,
             "#issue-comment-form[data-file-drop] textarea[phx-hook='MarkdownPaste'][data-upload-form='issue-comment-form-upload']"
           )

    Req.Test.expect(ObjectStorage, fn r2 -> Plug.Conn.send_resp(r2, 200, "") end)

    view
    |> file_input("#issue-comment-form-upload", :file, [%{name: "tab.png", content: "PNG_BYTES", type: "image/png"}])
    |> render_upload("tab.png")

    render_async(view)
    assert_push_event(view, "insert_file", %{form: "issue-comment-form-upload", url: url, image: true})
    assert url =~ "/issues/#{issue_id}/assets/"

    view |> element("#issue-comment-form") |> render_submit(%{"body" => "From the task:\n\n![tab.png](#{url})"})

    assert has_element?(view, "#issue-comments img[src='#{url}'][alt='tab.png']")
    assert has_element?(view, "#issue-comment-form-body-1")

    [thread_id] = Repo.all(from(c in Comment, where: c.issue_id == ^issue_id, select: c.id))

    assert has_element?(
             view,
             "#comment-reply-form-#{thread_id} textarea[data-upload-form='comment-reply-form-#{thread_id}-upload']"
           )

    assert has_element?(view, "form#comment-reply-form-#{thread_id}-upload input[type='file']")
  end

  test "the Issue tab edits the issue's priority and follows its blockers without a reload", %{conn: conn} do
    key = "Tab#{System.unique_integer([:positive])}"

    {:ok, local} =
      Projects.create_project(system_scope(), %{
        name: "Edited from a task",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        clone_path: "/tmp/#{key}"
      })

    {:ok, %Issue{id: issue_id} = issue} = Issues.create_issue(system_scope(), local, %{title: "Kept in Rail"})

    {:ok, %Issue{identifier: blocker_identifier} = blocker} =
      Issues.create_issue(system_scope(), local, %{title: "First"})

    {:ok, task} = Pipeline.create_task(issue, :plan)
    stub(Issues, :get_blockers, fn issues -> call_original(Issues, :get_blockers, [issues]) end)

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")
    render_async(view)

    view |> element("#issue-priority-high") |> render_click()

    assert %Issue{priority: :high} = Repo.get!(Issue, issue_id)
    assert has_element?(view, "#issue-priority", "High")

    :ok = Issues.block_issue(system_scope(), blocker, issue)
    render_async(view)
    assert has_element?(view, "#issue-blocked-by-#{blocker_identifier}", "First")

    # Another pair's relation, or one heard on another tab, reads nothing again.
    {:ok, third} = Issues.create_issue(system_scope(), local, %{title: "Third"})
    :ok = Issues.block_issue(system_scope(), blocker, third)
    render_async(view)
    assert has_element?(view, "#issue-blocked-by-#{blocker_identifier}")

    render_patch(view, ~p"/tasks/#{task.id}?item=plan")
    :ok = Issues.unblock_issue(system_scope(), blocker, issue)
    refute has_element?(view, "#issue-blocked-by")
  end

  test "the Issue tab changes the status from Properties and leaves the task where it is", %{
    conn: conn,
    task: %{id: task_id, stage: stage, issue_id: issue_id} = task
  } do
    stub(Issues, :get_statuses, fn _scope, _project ->
      {:ok, [%{id: "st_review", name: "In Review", state: :in_review}]}
    end)

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")

    view |> element("#issue-status") |> render_click()
    render_async(view)

    view |> element("#issue-status-picker-#{issue_id}-status-st_review") |> render_click()

    assert has_element?(view, "#issue-status", "In Review")
    assert has_element?(view, "#task-page")
    assert %Issue{state: :in_review} = Repo.get!(Issue, issue_id)
    assert %Task{id: ^task_id, stage: ^stage} = Repo.get!(Task, task_id)
  end

  test "a tab with no issue loaded changes nothing on an owner or comment event", %{
    conn: conn,
    task: task,
    scope: scope
  } do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    refute has_element?(view, "#issue-page")

    render_click(view, "assign", %{"user_id" => scope.user.id})
    render_submit(view, "comment", %{"body" => "Nowhere to go"})

    assert %Issue{owner_user_id: nil} = Repo.get!(Issue, task.issue_id)
    assert has_element?(view, "#task-page")
  end

  test "the Issue tab lists sub-issues and blockers, reads blockers once per opening, and follows a sub-issue", %{
    conn: conn,
    task: task,
    issue: issue,
    project: project
  } do
    sub_issue =
      %Issue{}
      |> Issue.tracker_changeset(%{
        project_id: project.id,
        identifier: "TLV-2",
        title: "A piece of it",
        state: :todo,
        parent_id: issue.id
      })
      |> Repo.insert!()

    test_pid = self()

    stub(Issues, :get_blockers, fn [%Issue{id: id}] ->
      send(test_pid, :blockers_read)
      blocker = %Issue{id: "iss_tlv_b", identifier: "TLV-9", title: "First", state: :todo}
      %{id => %{blocked_by: [%{issue: blocker, in_project: true}], blocks: []}}
    end)

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")
    render_async(view)
    assert_received :blockers_read

    assert has_element?(view, "#issue-sub-issues", "0/1")
    assert has_element?(view, "#issue-sub-issues a[href='/issues/TLV-2']", "A piece of it")
    assert has_element?(view, "#issue-blocked-by a[href='/issues/TLV-9']", "First")

    # A run event reads the issue again, but not its blockers.
    send(view.pid, {:run_changed, "run_elsewhere"})
    render_async(view)
    refute_received :blockers_read

    assert {:ok, _issue} =
             Issues.set_issue_status(system_scope(), sub_issue, %{id: "done", name: "Done", state: :done})

    assert has_element?(view, "#issue-sub-issues", "1/1")
    refute_received :blockers_read

    # Its own issue changing reads its blockers again, and so does opening the tab again.
    send(view.pid, {:issue_changed, task.issue_id})
    render_async(view)
    assert_received :blockers_read

    render_patch(view, ~p"/tasks/#{task.id}?item=plan")
    refute has_element?(view, "#issue-page")
    render_patch(view, ~p"/tasks/#{task.id}?item=issue")
    render_async(view)
    assert_received :blockers_read
    assert has_element?(view, "#issue-blocked-by")

    # A read that fails leaves the last answer where it was.
    stub(Issues, :get_blockers, fn _issues -> raise "The blockers are down" end)
    send(view.pid, {:issue_changed, task.issue_id})
    render_async(view)
    assert has_element?(view, "#issue-blocked-by")
  end

  test "the Issue tab lands on the cleaned-up page when its issue is gone", %{conn: conn, task: task} do
    assert {:ok, %{pid: view_pid} = view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")
    render_async(view)
    assert has_element?(view, "#issue-page")

    # As a project's removal takes its issues.
    Repo.delete_all(from(i in Issue, where: i.id == ^task.issue_id))
    Phoenix.PubSub.broadcast(Rail.PubSub, "issues", {:issue_changed, task.issue_id})

    assert has_element?(view, "#task-cleaned-up")
    refute has_element?(view, "#issue-page")
    assert Process.alive?(view_pid)
  end

  test "an Issue tab whose task another tab discarded stays cleaned up when the issue then changes", %{
    conn: conn,
    task: task
  } do
    stub(Git, :delete_remote_branch, fn _project, _branch -> :ok end)
    assert {:ok, %{pid: view_pid} = view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")
    render_async(view)
    assert {:ok, other, _html} = live(conn, ~p"/tasks/#{task.id}")

    other |> element("#discard-task") |> render_click()
    other |> element("#confirm-discard") |> render_click()
    assert_redirect(other, ~p"/issues/#{task.issue_id}", 1_000)
    eventually(fn -> assert has_element?(view, "#task-cleaned-up") end)

    assert {:ok, %Issue{}} =
             Issues.edit_issue(system_scope(), Repo.get!(Issue, task.issue_id), %{"title" => "Retitled after the discard"})

    assert has_element?(view, "#task-cleaned-up")
    assert Process.alive?(view_pid)
  end

  test "a question that belongs to another task cannot be answered or dismissed from this one", %{
    conn: conn,
    task: task,
    project: project,
    role: role,
    run: run
  } do
    {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})

    %Question{id: own_id} = Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which cache?"})

    other_issue =
      %Issue{}
      |> Issue.tracker_changeset(%{
        project_id: project.id,
        identifier: "TLV-2",
        title: "Another task's issue",
        state: :todo
      })
      |> Repo.insert!()
      |> Repo.preload(:project)

    {:ok, other_task} = Pipeline.create_task(other_issue, :plan)
    on_exit(fn -> File.rm_rf(other_task.scratch_path) end)

    {:ok, other_run} =
      Pipeline.create_run(%{
        task_id: other_task.id,
        role_id: role.id,
        status: :blocked_on_input,
        stage_outcome: :in_progress,
        started_at: DateTime.utc_now()
      })

    %Question{id: question_id} =
      Repo.insert!(%Question{task_id: other_run.task_id, run_id: other_run.id, prompt: "Which database?"})

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    card = with_target(view, "#question-card-#{run.id}")

    render_submit(card, "answer_question", %{"question_id" => question_id, "answer" => "Postgres"})
    render_click(card, "dismiss_question", %{"question_id" => question_id})

    assert {:ok, %Question{status: :pending, answer: nil}} = Pipeline.get_question(question_id)
    assert {:ok, %Question{status: :pending}} = Pipeline.get_question(own_id)
  end

  describe "the items beside the page" do
    test "the issue comes first and the stage's item is the one open", %{conn: conn, task: task} do
      assert {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      ids =
        html |> Floki.parse_document!() |> Floki.find("#review-items [data-qa='review_item']") |> Floki.attribute("id")

      assert ids == ["review-item-issue", "review-item-plan", "review-item-comments"]
      assert has_element?(view, "#review-item-issue[title='Issue: TLV-1']")
      assert has_element?(view, "#review-item-plan[aria-current='true']")
      assert has_element?(view, "[data-qa='plan-stage']")
    end

    test "the Plan item has the conversation beside it, and every other item only its trays under it", %{
      conn: conn,
      task: task,
      project: project
    } do
      {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)

      {:ok, _built} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: engineer.id,
          status: :finished,
          started_at: DateTime.utc_now()
        })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      assert has_element?(view, "#plan-chat #conversation-tab-root")
      assert has_element?(view, "#plan-chat #conversation-agents")
      assert has_element?(view, "#plan-chat #chat-input")
      refute has_element?(view, "#conversation-tray")

      view |> element("#review-item-issue") |> render_click()

      assert has_element?(view, "#conversation-tray")
      refute has_element?(view, "#plan-chat")
      refute has_element?(view, "#conversation-tab-root")
      refute has_element?(view, "#conversation-agents")
    end

    test "a link to the old Chat item opens the Plan item with the conversation beside it", %{
      conn: conn,
      task: task,
      role: role
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=conversation")

      assert has_element?(view, "#review-pane[data-item=plan]")
      assert has_element?(view, "#review-item-plan[aria-current='true']")
      assert has_element?(view, "[data-qa='plan-stage']")
      assert has_element?(view, "#plan-chat #conversation-role-#{role.id}")
      refute has_element?(view, "#review-item-conversation")
    end

    test "the issue item reads the ticket", %{conn: conn, task: task, issue: issue} do
      {:ok, _described} = Issues.update_issue(issue, %{description: "What the human asked for."})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#review-item-issue") |> render_click()

      assert has_element?(view, "[data-qa='issue-description']", "What the human asked for.")
      assert_patch(view, ~p"/tasks/#{task.id}?item=issue")

      # The issue is read on its own, and the task it is already on is not a link.
      refute has_element?(view, "[data-qa='plan-stage']")
      refute has_element?(view, "[data-qa='conversation-tab']")
      refute has_element?(view, "[data-qa='issue-task-link']")
    end

    test "a plan the task has moved past is read without an Approve for someone who cannot approve it", %{
      conn: conn,
      task: task,
      project: project
    } do
      {:ok, _ticket} = Pipeline.save_plan(task, %{title: "A ticket", description: "The ticket as approved."})

      {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)

      {:ok, task} = Pipeline.update_task(task, %{stage: :engineer})

      {:ok, _building} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: engineer.id,
          status: :running,
          started_at: DateTime.utc_now()
        })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#review-item-plan") |> render_click()

      assert has_element?(view, "[data-qa='plan_ticket']", "The ticket as approved.")
      refute has_element?(view, "#task-approve-plan")
    end

    # Only Plan, and then the review agent, take messages; any other agent's run is its record.
    test "an agent with no stage of its own is read beside the plan as a record", %{
      conn: conn,
      task: task,
      project: project
    } do
      {:ok, qa} = Roles.get_role(project_id: project.id, stage: :qa)

      {:ok, _testing} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: qa.id,
          status: :running,
          started_at: DateTime.utc_now()
        })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan&agent=qa")

      assert has_element?(view, "#conversation-role-#{qa.id}")
      assert has_element?(view, "#conversation-closed", "This is a record of what this agent did.")
      refute has_element?(view, "#composer-root")
    end

    test "an agent that has not run is not offered beside the plan", %{conn: conn, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      refute has_element?(view, "#conversation-agent-engineer")
    end

    test "the Plan item counts the questions its conversation's run is waiting on", %{conn: conn, task: task, run: run} do
      {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
      blocked = Repo.preload(blocked, task: :issue)

      Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which flow?"})
      Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "How many?"})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      assert has_element?(view, "#review-item-plan [data-qa='review_item_badge']", "2")

      # An answer saved but not yet sent is not something the run is still waiting on.
      view |> form("#answer-question-form", %{"answer" => "Checkout"}) |> render_submit()
      assert has_element?(view, "#review-item-plan [data-qa='review_item_badge']", "1")

      view |> form("#answer-question-form", %{"answer" => "Three"}) |> render_submit()
      refute has_element?(view, "#review-item-plan [data-qa='review_item_badge']")
    end

    test "the item the URL names is the one that opens, and stays open as the task moves on", %{
      conn: conn,
      task: task,
      project: project
    } do
      {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)

      {:ok, _building} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: engineer.id,
          status: :running,
          started_at: DateTime.utc_now()
        })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")
      assert has_element?(view, "#review-item-issue[aria-current='true']")
      refute has_element?(view, "#review-item-diff")

      # Git is only ever asked through Rail.Git, so the worktree is a directory, on a branch git cannot read.
      worktree = Path.join(task.scratch_path, "worktree")
      Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
      {:ok, _moved} = Pipeline.update_task(task, %{stage: :engineer, worktree_path: worktree})

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      send(view.pid, :task_changed)

      assert has_element?(view, "#review-item-diff")
      assert has_element?(view, "#review-item-issue[aria-current='true']")
    end
  end

  describe "the Learnings item" do
    setup %{project: project, task: task} do
      {:ok, task} =
        Pipeline.update_task(task, %{stage: :finalize, pr_number: 88, marked_ready_at: DateTime.utc_now()})

      {:ok, curator} = Roles.get_role(project_id: project.id, stage: :curator)

      {:ok, curator_run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: curator.id,
          status: :running,
          conversation_id: "sess_tlv_curator",
          started_at: DateTime.utc_now()
        })

      %{task: task, curator: curator, curator_run: curator_run}
    end

    test "a tester sees the proposals with no link to All learnings", %{conn: conn, scope: %{user: user}, task: task} do
      {:ok, _user} = Users.update_user(system_scope(), user, %{role: :tester})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")

      assert has_element?(view, "#task-learnings-empty", "The curator is reading this task")
      refute has_element?(view, "#task-learnings-all")
    end

    test "the curator's conversation sits beside it and takes a message, which waits while it works", %{
      conn: conn,
      task: task,
      curator: curator,
      curator_run: curator_run
    } do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")

      assert has_element?(view, "#plan-chat #conversation-role-#{curator.id}")
      refute has_element?(view, "#plan-chat #conversation-closed")

      view |> element("#chat-composer-form") |> render_submit(%{"message" => "Narrow the broadcast rule"})
      assert %Run{pending_chat: "Narrow the broadcast rule"} = Repo.reload!(curator_run)
    end

    test "a proposal the curator saves shows without a reload, and another project's change reads nothing", %{
      conn: conn,
      task: task
    } do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")
      assert has_element?(view, "#task-learnings-empty", "The curator is reading this task")
      assert has_element?(view, "#task-learnings-all[href='/learnings']", "All learnings")

      # The broadcast has the page update the item, which lands after the next read of the page.
      {:ok, proposal} = Learnings.save_task_proposal(task, %{action: "add", rule: "Lock the row.", kind: "qa"})

      eventually(fn ->
        assert has_element?(view, "#proposal-#{proposal.id}", "Lock the row.")
        assert has_element?(view, "#review-item-learnings [data-qa=review_item_badge]", "1")
      end)

      reject(Learnings, :list_learning_proposals, 1)
      send(view.pid, {:learnings_changed, "prj_another"})
      assert has_element?(view, "#proposal-#{proposal.id}")
    end

    test "once the task merges the conversation reads closed, and its proposals stay with their decisions", %{
      conn: conn,
      task: task,
      curator_run: curator_run
    } do
      {:ok, proposal} = Learnings.save_task_proposal(task, %{action: "add", rule: "Lock the row.", kind: "qa"})
      {:ok, _approved} = Learnings.approve_learning_proposal(system_scope(), proposal)
      {:ok, _done} = Pipeline.update_run(curator_run, %{status: :finished, stage_outcome: :done})
      {:ok, _merged} = Pipeline.update_task(task, %{stage: :merged, merged_at: DateTime.utc_now()})

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")

      assert has_element?(view, "#plan-chat #conversation-closed", "This task is merged, so this conversation is closed.")
      refute has_element?(view, "#plan-chat #chat-input")
      assert has_element?(view, "#proposal-#{proposal.id} [data-qa=proposal-approved]", "Approved")
    end

    test "Retry on a curator that failed starts the curator again and leaves the review agent alone", %{
      conn: conn,
      project: project,
      task: task,
      curator_run: %Run{id: curator_id} = curator_run
    } do
      {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)

      {:ok, lead_run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: lead.id,
          status: :finished,
          stage_outcome: :done,
          conversation_id: "sess_tlv_lead",
          started_at: DateTime.utc_now()
        })

      {:ok, _failed} = Pipeline.update_run(curator_run, %{status: :failed, error: "Exited with code 1"})
      stub(Git, :get_or_create_worktree, fn _project, task -> {:ok, task.worktree_path} end)
      stub(Git, :branch_fingerprint, fn _path -> nil end)

      expect(Tools, :start_os_process, fn %Run{id: ^curator_id} = spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")
      view |> element("#plan-chat #retry-run") |> render_click()

      assert %Run{status: :running, error: nil} = Repo.reload!(curator_run)
      assert %Run{status: :finished, stage_outcome: :done} = Repo.reload!(lead_run)
    end

    test "a link to the item on a task with no curator run opens what the task waits on", %{
      conn: conn,
      task: task,
      curator_run: curator_run
    } do
      Repo.delete!(curator_run)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")

      refute has_element?(view, "#review-item-learnings")
      assert has_element?(view, "#review-pane[data-item=findings]")
    end
  end

  describe "the Plan stage" do
    setup %{project: project, task: task, run: run, scope: scope} do
      # A tech lead who owns the task approves its plan without it being sent first.
      {:ok, _lead} = Users.update_user(system_scope(), scope.user, %{tech_lead: true})
      Repo.update_all(from(i in Issue, where: i.id == ^task.issue_id), set: [owner_user_id: scope.user.id])

      # Git is only ever asked through Rail.Git, so the worktree is a directory, on a branch git cannot read.
      worktree = Path.join(task.scratch_path, "worktree")
      Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
      {:ok, task} = Pipeline.update_task(task, %{worktree_path: worktree})

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      {:ok, run} = Pipeline.update_run(run, %{conversation_id: "sess_plan_stage"})
      design_dir = Path.join(task.scratch_path, "design")
      File.mkdir_p!(design_dir)
      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      stub(Git, :get_or_create_worktree, fn _project, task -> {:ok, task.worktree_path} end)

      roles =
        Map.new([:plan, :engineer], fn stage ->
          {:ok, role} = Roles.get_role(project_id: project.id, stage: stage)
          {stage, role}
        end)

      save_ticket = fn ->
        description = "## Problem\n\nSlow.\n\n## Acceptance criteria\n\n- One\n- Two\n- Three\n- Four\n"
        {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Sandboxes show usage", description: description})
      end

      save_options = fn keys ->
        for key <- keys do
          File.write!(Path.join(design_dir, "#{key}.html"), "<h1>#{key}</h1>")
          File.write!(Path.join(design_dir, "#{key}.png"), "png bytes")
          title = String.capitalize(key)

          {:ok, _option} =
            Pipeline.save_design_option(task, %{
              key: key,
              title: title,
              summary: "#{title} summary.",
              good_at: ["Fast"],
              costs: ["Busy at 1280px"],
              assumptions: "Ten per page."
            })
        end
      end

      save_plan = fn design ->
        {:ok, _plan} =
          Pipeline.save_plan(task, %{
            plan: String.replace(@plan, "Extend the module.", "For #{design || "nobody"}."),
            design: design
          })
      end

      %{
        task: task,
        run: run,
        roles: roles,
        design_dir: design_dir,
        save_ticket: save_ticket,
        save_options: save_options,
        save_plan: save_plan
      }
    end

    test "each output shows the moment it is saved, in every page open on the task", %{
      conn: conn,
      task: task,
      run: run,
      save_ticket: save_ticket,
      save_options: save_options,
      save_plan: save_plan
    } do
      {:ok, _working} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})

      assert {:ok, one, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, two, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(one, "#plan-tab-ticket-working")
      assert has_element?(one, "#plan-ticket-pending", "Writing the ticket")

      save_ticket.()

      for view <- [one, two] do
        _settled = render(view)
        refute has_element?(view, "#plan-tab-ticket-working")
        assert has_element?(view, "#plan-section-ticket [data-qa='plan_ticket']", "Slow.")
      end

      save_options.(["cards"])

      for view <- [one, two] do
        _settled = render(view)
        assert has_element?(view, "#plan-tab-design-working")
        assert has_element?(view, "#plan-section-ticket [data-qa='plan_ticket']", "Slow.")
        assert has_element?(view, "#plan-section-design #design-tab-cards", "Cards")
        assert has_element?(view, "#plan-section-design #design-tab-building-2", "Being built")
        assert has_element?(view, "#plan-section-design #pick-design-cards:not([disabled])")
      end

      save_plan.(nil)

      for view <- [one, two] do
        _settled = render(view)
        assert has_element?(view, "#plan-section-plan [data-qa='plan_plan']")
        refute has_element?(view, "#task-approve-plan")
      end
    end

    test "a pick while Plan is working moves every page open on the task to the picked design", %{
      conn: conn,
      task: task,
      run: run,
      save_ticket: save_ticket,
      save_options: save_options
    } do
      save_ticket.()
      save_options.(["cards", "table", "timeline"])
      {:ok, _working} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})

      assert {:ok, one, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, two, _html} = live(conn, ~p"/tasks/#{task.id}")

      one |> element("#design-tab-table") |> render_click()
      one |> element("#pick-design-table") |> render_click()

      for view <- [one, two] do
        _settled = render(view)
        refute has_element?(view, "[id^='pick-design-']")
        refute has_element?(view, "[role='tablist'][aria-label='Design options']")
        assert has_element?(view, ~s(iframe[id^='design-page-table-'][src*="comments=1"]))
      end
    end

    test "a run starting, stopping or failing keeps the ticket, the design and the plan on the page", %{
      conn: conn,
      task: task,
      run: run,
      save_ticket: save_ticket
    } do
      {:ok, working} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#plan-section-ticket #plan-ticket-pending")

      save_ticket.()
      _settled = render(view)
      assert has_element?(view, "#plan-tab-design-working")
      assert has_element?(view, "#plan-section-ticket [data-qa='plan_ticket']", "Slow.")

      {:ok, stopped} = Pipeline.update_run(working, %{status: :finished})
      send(view.pid, {:run_changed, run.id})

      for section <- ["ticket", "design", "plan"], do: assert(has_element?(view, "#plan-section-#{section}"))

      {:ok, restarted} = Pipeline.update_run(stopped, %{status: :running})
      send(view.pid, {:run_changed, run.id})

      for section <- ["ticket", "design", "plan"], do: assert(has_element?(view, "#plan-section-#{section}"))

      {:ok, _failed} = Pipeline.update_run(restarted, %{status: :finished, error: "Plan ran out of turns."})
      send(view.pid, {:run_changed, run.id})

      assert has_element?(view, "[data-qa='task_status_chip']", "Plan failed")
      assert has_element?(view, "#plan-section-ticket [data-qa='plan_ticket']", "Slow.")
    end

    test "the ticket, the design and the plan are tabs that come back with the Plan item, and Use this design picks at Plan, the message saying only what was picked",
         %{
           conn: conn,
           task: task,
           run: run,
           design_dir: dir,
           save_ticket: save_ticket,
           save_options: save_options
         } do
      save_ticket.()
      save_options.(["cards", "table", "timeline"])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      refute has_element?(view, "#plan-items")

      assert ["plan-section-ticket", "plan-section-design", "plan-section-plan"] =
               view
               |> render()
               |> Floki.parse_document!()
               |> Floki.find("#plan-pane [data-qa='plan_section']")
               |> Floki.attribute("id")

      assert ["plan-tab-ticket", "plan-tab-design", "plan-tab-plan"] =
               view
               |> render()
               |> Floki.parse_document!()
               |> Floki.find("#plan-pane [data-qa='plan_tab']")
               |> Floki.attribute("id")

      assert has_element?(view, "#plan-section-ticket [data-qa='plan_ticket']", "Slow.")
      assert has_element?(view, "#plan-section-design #design-tab-cards", "Cards")
      assert has_element?(view, "#plan-section-plan #plan-plan-pending")
      assert has_element?(view, "[data-qa='task_status_chip']", "Pick a design")
      assert has_element?(view, "#plan-tab-design-waiting")
      refute has_element?(view, "#task-approve-plan")

      view |> element("#review-item-issue") |> render_click()
      refute has_element?(view, "[data-qa='plan-stage']")

      view |> element("#review-item-plan") |> render_click()
      assert has_element?(view, "#plan-section-ticket [data-qa='plan_ticket']", "Slow.")
      assert has_element?(view, "#plan-tab-design-waiting")

      view |> element("#design-tab-table") |> render_click()
      assert has_element?(view, "#design-option-title", "Table")

      view |> element("#pick-design-table") |> render_click()

      assert File.read!(Path.join(dir, "picked")) == "table"
      assert Enum.any?(Pipeline.list_run_events(run), &(&1.line =~ ~r/^\[human:[^\]]+\] I picked Table \(table\)\.$/))
      refute has_element?(view, "#plan-tab-design-waiting")
      assert has_element?(view, "#plan-section-design #design-option-table", "Picked")
      assert has_element?(view, "#design-costs", "Busy at 1280px")
      assert has_element?(view, "#design-assumptions", "Ten per page.")
      refute has_element?(view, "[role='tablist'][aria-label='Design options']")
    end

    test "every option offers Use this design in the Comment row with no Open, and it picks the option shown", %{
      conn: conn,
      task: task,
      design_dir: dir,
      save_ticket: save_ticket,
      save_options: save_options
    } do
      save_ticket.()
      save_options.(["cards", "table", "timeline"])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      for key <- ["cards", "table", "timeline"] do
        view |> element("#design-tab-#{key}") |> render_click()

        assert has_element?(view, "#design-option-title", String.capitalize(key))
        assert has_element?(view, "#design-comment-control #pick-design-#{key}", "Use this design")
        assert has_element?(view, "[data-qa='pick_design']")
        refute has_element?(view, "[id^='open-design-']")
      end

      view |> element("#design-comment-control #pick-design-timeline") |> render_click()

      assert File.read!(Path.join(dir, "picked")) == "timeline"
    end

    test "the picked design keeps its frame, takes the overlay only after the pick, and has nothing between the summary and Good at",
         %{conn: conn, task: task, save_ticket: save_ticket, save_options: save_options} do
      save_ticket.()
      save_options.(["cards", "table", "timeline"])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#design-tab-table") |> render_click()

      assert has_element?(view, "iframe[id^='design-page-table-']")
      refute has_element?(view, ~s(iframe[src*="comments=1"]))

      view |> element("#pick-design-table") |> render_click()

      assert has_element?(view, ~s(iframe[id^='design-page-table-'][src*="comments=1"]))
      refute has_element?(view, "[id^='open-design-']")
      refute has_element?(view, "[id^='pick-design-']")
      refute has_element?(view, "#pick-in-conversation")

      assert [_frame, title_block, good_at, _costs, _assumptions] =
               view |> render() |> Floki.parse_document!() |> Floki.find("#design-option-table > *")

      assert Floki.text(title_block) =~ "Table summary."
      assert Floki.attribute(good_at, "id") == ["design-good-at"]
    end

    test "a pick of another option than the plan's shows the pick while the plan says it is revising", %{
      conn: conn,
      task: task,
      save_ticket: save_ticket,
      save_options: save_options,
      save_plan: save_plan
    } do
      save_ticket.()
      save_options.(["cards", "table", "timeline"])
      save_plan.("cards")

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#design-tab-table") |> render_click()
      view |> element("#pick-design-table") |> render_click()

      assert has_element?(view, "#plan-section-design #design-option-table", "Picked")
      assert has_element?(view, "#plan-tab-plan-working")
    end

    test "a pick of another option than the plan's says it is being revised, and offers no Approve", %{
      conn: conn,
      task: task,
      run: run,
      design_dir: dir,
      save_ticket: save_ticket,
      save_options: save_options,
      save_plan: save_plan
    } do
      save_ticket.()
      save_options.(["cards", "table", "timeline"])
      save_plan.("cards")
      File.write!(Path.join(dir, "picked"), "table")
      {:ok, working} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#plan-tab-plan-working")

      assert has_element?(
               view,
               "#plan-section-plan #plan-revising",
               "Being revised for Table. Below is the plan written for Cards."
             )

      refute has_element?(view, "#task-approve-plan")

      {:ok, _stopped} = Pipeline.update_run(working, %{status: :finished})
      send(view.pid, :task_changed)

      refute has_element?(view, "#plan-tab-plan-working")
      assert has_element?(view, "#plan-revising", "Not yet revised for Table. Below is the plan written for Cards.")

      # The header's Approve is offered on any saved plan, and says why this one cannot be approved.
      view |> element("#task-approve-plan") |> render_click()
      assert has_element?(view, "#task-actions-error", "The plan is not written for the picked design yet.")
      assert %Task{stage: :plan} = Repo.reload!(task)

      Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [design: nil])
      send(view.pid, {:output_saved, task.id})
      _settled = render(view)
      assert has_element?(view, "#plan-revising", "Below is the plan written before the pick.")
    end

    test "Approve moves the task to Engineer only once the ticket, the pick and the plan for it are saved", %{
      conn: conn,
      task: task,
      run: run,
      design_dir: dir,
      save_ticket: save_ticket,
      save_options: save_options,
      save_plan: save_plan
    } do
      {:ok, working} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      refute has_element?(view, "#task-approve-plan")

      # Plan saves its outputs as it works, and Approve is offered once it stops.
      save_ticket.()
      save_options.(["cards", "table", "timeline"])
      save_plan.(nil)
      send(view.pid, {:output_saved, task.id})
      _settled = render(view)
      refute has_element?(view, "#task-approve-plan")

      {:ok, _stopped} = Pipeline.update_run(working, %{status: :finished, stage_outcome: :done})
      send(view.pid, {:run_changed, run.id})

      view |> element("#task-approve-plan") |> render_click()
      assert has_element?(view, "#task-actions-error", "Pick a design before approving.")

      File.write!(
        Path.join(dir, "manifest.json"),
        ~s({"options": [{"key": "table", "title": "Table", "summary": "Dense."}]})
      )

      File.write!(Path.join(dir, "picked"), "table")
      view |> element("#task-approve-plan") |> render_click()
      assert has_element?(view, "#task-actions-error", "The plan is not written for the picked design yet.")

      save_plan.("table")
      send(view.pid, {:output_saved, task.id})
      _settled = render(view)
      # A double click approves once, and the button keeps its icon after the click is answered.
      assert has_element?(view, "#task-approve-plan[data-no-repeat]", "Approve plan")
      refute has_element?(view, "#task-approve-plan[phx-disable-with]")
      assert has_element?(view, "#task-approve-plan .pi-check")

      # The picked design's image goes up beside the issue.
      Req.Test.expect(ObjectStorage, fn r2 ->
        assert %Plug.Conn{method: "PUT"} = r2
        Plug.Conn.send_resp(r2, 200, "")
      end)

      view |> element("#task-approve-plan") |> render_click()

      assert %Task{stage: :engineer} = Repo.reload!(task)
      assert %Issue{title: "Sandboxes show usage", description: description} = Repo.get!(Issue, task.issue_id)
      assert description =~ "## Design: Table"

      assert %Round{plan: content} = Repo.get_by(Round, task_id: task.id)
      assert content =~ "For table."
    end

    test "an Approve clicked on a page that has not caught up approves the work already started, and the page catches up",
         %{conn: conn, task: task, save_ticket: save_ticket, save_plan: save_plan} do
      save_ticket.()
      save_plan.(nil)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      {:ok, _moved} = Pipeline.update_task(task, %{stage: :engineer})

      view |> element("#task-approve-plan") |> render_click()

      refute has_element?(view, "#task-actions-error")
      refute has_element?(view, "#task-approve-plan")
      assert has_element?(view, "[data-qa='task_status_chip']", "Queued for Implement")
      assert %Round{approved_at: %DateTime{}} = Pipeline.read_plan(task)
    end

    test "a pick clicked on a page that has not caught up is refused, saying where the task is", %{
      conn: conn,
      task: task,
      save_ticket: save_ticket,
      save_options: save_options
    } do
      save_ticket.()
      save_options.(["cards", "table", "timeline"])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      {:ok, _moved} = Pipeline.update_task(task, %{stage: :engineer})

      view |> element("#pick-design-cards") |> render_click()

      assert has_element?(view, "#plan-error", "This task is at Implement, not Plan.")
    end

    test "a turn that ended short shows its error, the options it is short of, and where to pick", %{
      conn: conn,
      task: task,
      run: run,
      save_ticket: save_ticket,
      save_options: save_options
    } do
      save_ticket.()
      save_options.(["cards", "table"])
      error = "The Plan agent saved 2 design options. It needs at least 3, or a pick."
      {:ok, _failed} = Pipeline.update_run(run, %{error: error, stage_outcome: :in_progress})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "[data-qa='task_status_chip']", "Plan failed")
      assert has_element?(view, "[data-qa='task_error_card']", error)
      refute has_element?(view, "#plan-tab-design-waiting")
      assert has_element?(view, "#plan-section-design #design-tab-missing-3", "Not saved")
      assert has_element?(view, "#design-comment-control #pick-in-conversation", "Pick in the conversation.")
      refute has_element?(view, "#pick-design-cards")
      refute has_element?(view, "[id^='open-design-']")
      assert has_element?(view, "#plan-section-plan #plan-plan-pending")
    end

    test "a stopped Plan run says how to pick it up: a message when it has a conversation, Retry when it has none", %{
      conn: conn,
      task: task,
      run: run
    } do
      {:ok, _stopped} = Pipeline.update_run(run, %{stage_outcome: :in_progress})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#plan-ticket-pending", "Send it a message in the conversation")

      {:ok, _moved} = Pipeline.update_run(Repo.reload!(run), %{conversation_id: nil})
      send(view.pid, :task_changed)

      assert has_element?(
               view,
               "#plan-ticket-pending",
               "Retry it from the conversation to start it again from its brief."
             )

      assert has_element?(view, "#plan-design-pending", "Retry it from the conversation")
      assert has_element?(view, "#plan-plan-pending", "Retry it from the conversation")

      assert has_element?(view, "#plan-chat #retry-run")
    end

    test "a change with no screen says so, and Approve needs only the ticket and the plan, stays through another task's move and says so when a run started since",
         %{conn: conn, task: task, run: run, save_ticket: save_ticket, save_plan: save_plan} do
      save_ticket.()
      save_plan.(nil)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "[data-qa='task_status_chip']", "Review the plan")
      assert has_element?(view, "#plan-section-ticket [data-qa='plan_ticket']", "Slow.")
      refute has_element?(view, "#plan-tab-design-waiting")
      assert has_element?(view, "#task-approve-plan")
      assert has_element?(view, "#plan-section-design #plan-design-none", "No screen in this change")
      assert has_element?(view, "#plan-section-plan [data-qa='plan_plan']", "For nobody.")

      # A page left open ignores another task's move.
      send(view.pid, {:pipeline_changed, "tsk_another"})
      assert has_element?(view, "#task-approve-plan")

      # Written past `update_run/2`, whose broadcast would take the button away before the page can be raced.
      run |> Run.changeset(%{status: :running, stage_outcome: :in_progress}) |> Repo.update!()
      view |> element("#task-approve-plan") |> render_click()

      assert has_element?(view, "#task-actions-error", "Something is still running on this task.")
      assert %Task{stage: :plan} = Repo.reload!(task)
    end

    test "a subagent line opens on its own transcript, a refused save with its reason", %{
      conn: conn,
      task: task,
      run: run
    } do
      Pipeline.append_run_events(run.id, nil, [
        "[subagent toolu_ar] architect · plan from the ticket",
        "[within toolu_ar] Reading the code.",
        "[within toolu_ar] [tool] mcp__rail__save_plan",
        "[within toolu_ar] [tool error mcp__rail__save_plan] Refused, nothing saved. plan: must open with the heading.",
        "[subagent end toolu_ar]"
      ])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      refute has_element?(view, "[data-qa='subagent-transcript']")

      view |> element("[data-qa='subagent-block'][data-status='done'] button") |> render_click()
      assert has_element?(view, "[data-qa='subagent-transcript']", "Reading the code.")

      view |> element("[data-qa='subagent-transcript'] [data-qa='activity-tile'] button") |> render_click()
      assert has_element?(view, "[data-qa='subagent-transcript'] [data-qa='activity-step']", "must open with the heading")

      view |> element("[data-qa='subagent-block'][data-status='done'] > button") |> render_click()
      refute has_element?(view, "[data-qa='subagent-transcript']")
    end

    test "a plan in the sheet's sections lays out as cards with no diagrams", %{
      conn: conn,
      task: task,
      save_ticket: save_ticket
    } do
      save_ticket.()
      {:ok, _plan} = Pipeline.save_plan(task, %{plan: sheet_plan()})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#plan-plan #plan-sheet #plan-group-pipeline #plan-card-1")
      refute has_element?(view, "#plan-plan figure")
      refute has_element?(view, "#plan-plan button[phx-value-view]")
    end

    test "after approval the Plan item shows the plan as approved", %{
      conn: conn,
      task: task,
      save_ticket: save_ticket,
      save_plan: save_plan
    } do
      save_ticket.()
      save_plan.(nil)

      Repo.update_all(from(r in Round, where: r.task_id == ^task.id),
        set: [plan: "## Implementation plan\n\nAs approved.", approved_at: DateTime.utc_now()]
      )

      {:ok, _moved} = Pipeline.update_task(task, %{stage: :engineer})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      assert has_element?(view, "#review-item-plan[title='Plan: Approved']")
      assert has_element?(view, "[data-qa='plan_plan']", "As approved.")
      refute has_element?(view, "[data-qa='plan_plan']", "For nobody.")
      refute has_element?(view, "#task-approve-plan")
    end

    test "every refusal a raced click can meet says why", %{
      conn: conn,
      task: task,
      run: run,
      design_dir: dir,
      save_ticket: save_ticket,
      save_options: save_options,
      save_plan: save_plan
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      stage = with_target(view, "#plan-stage")
      actions = with_target(view, "#task-actions")

      render_click(actions, "approve_plan", %{})
      assert has_element?(view, "#task-actions-error", "Plan has not saved a ticket yet.")

      save_ticket.()
      render_click(actions, "approve_plan", %{})
      assert has_element?(view, "#task-actions-error", "Plan has not saved a plan yet.")

      render_click(stage, "pick", %{"key" => "cards"})
      assert has_element?(view, "#plan-error", "No design options are saved yet.")

      save_options.(["cards", "table", "timeline"])
      save_plan.("cards")
      render_click(actions, "approve_plan", %{})
      assert has_element?(view, "#task-actions-error", "Pick a design before approving.")

      render_click(stage, "pick", %{"key" => "grid"})
      assert has_element?(view, "#plan-error", "That design option no longer exists.")

      File.write!(Path.join(dir, "picked"), "table")
      render_click(actions, "approve_plan", %{})
      assert has_element?(view, "#task-actions-error", "The plan is not written for the picked design yet.")

      render_click(stage, "pick", %{"key" => "cards"})
      assert has_element?(view, "#plan-error", "A design has already been picked.")

      save_plan.("table")
      File.touch!(Path.join(dir, "table.html"), System.os_time(:second) + 60)
      render_click(actions, "approve_plan", %{})
      assert has_element?(view, "#task-actions-error", "The screenshot is older than the design. Ask Plan to retake it.")

      File.rm!(Path.join(dir, "table.png"))
      render_click(actions, "approve_plan", %{})
      assert has_element?(view, "#task-actions-error", "The picked design has no screenshot yet.")

      File.rm!(Path.join(dir, "picked"))
      {:ok, _silent} = Pipeline.update_run(run, %{conversation_id: nil})
      send(view.pid, :task_changed)
      render_click(stage, "pick", %{"key" => "cards"})
      assert has_element?(view, "#plan-error", "Plan cannot be messaged yet.")
    end

    test "working in the question card does not read the outputs again", %{conn: conn, task: task, run: run} do
      {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
      blocked = Repo.preload(blocked, task: :issue)
      Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which layout?", options: ["A", "B"]})
      Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "How many per page?"})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      reject(&Pipeline.read_design/2)
      reject(&Pipeline.read_plan/1)

      view |> form("#answer-question-form", %{"answer" => "A, please"}) |> render_change()
      view |> element("#question-option-1") |> render_click()
      view |> element("#question-tab-1") |> render_click()
      assert has_element?(view, "#question-prompt", "How many per page?")
    end
  end

  describe "comments on the picked design" do
    setup %{task: task, run: run} do
      # Git is only ever asked through Rail.Git, so the worktree is a directory, on a branch git cannot read.
      worktree = Path.join(task.scratch_path, "worktree")
      Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
      {:ok, task} = Pipeline.update_task(task, %{worktree_path: worktree})

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      {:ok, run} = Pipeline.update_run(run, %{conversation_id: "sess_plan_comments"})
      dir = Path.join(task.scratch_path, "design")
      File.mkdir_p!(dir)
      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      stub(Git, :get_or_create_worktree, fn _project, task -> {:ok, task.worktree_path} end)

      for key <- ["waiting-lanes", "one-queue"] do
        File.write!(Path.join(dir, "#{key}.html"), ~s(<label id="group-by-project">Group by project</label>))
        File.write!(Path.join(dir, "#{key}.png"), "png bytes")
      end

      File.write!(
        Path.join(dir, "manifest.json"),
        ~s({"options": [{"key": "waiting-lanes", "title": "Lanes by what they wait on"}, {"key": "one-queue", "title": "One queue"}]})
      )

      pick = fn ->
        File.write!(
          Path.join(dir, "manifest.json"),
          ~s({"options": [{"key": "waiting-lanes", "title": "Lanes by what they wait on"}]})
        )

        File.rm!(Path.join(dir, "one-queue.html"))
        File.write!(Path.join(dir, "picked"), "waiting-lanes")
      end

      element = %{
        "selector" => "#group-by-project",
        "text" => "Group by project",
        "tag" => "label",
        "html" => ~s(<label id="group-by-project">Group by project</label>),
        "width" => 160,
        "height" => 20,
        "x" => 1300,
        "y" => 90
      }

      %{task: task, run: run, dir: dir, pick: pick, element: element}
    end

    test "the Comment control sits above the frame, outside it, before and after a pick, and before it is disabled with its reason, nothing turning commenting on",
         %{conn: conn, task: task, pick: pick, element: element} do
      for picked? <- [false, true] do
        if picked?, do: pick.()
        assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

        assert has_element?(view, "#design-comment-toggle")
        refute has_element?(view, "[id^='design-frame-'] #design-comment-control")

        html = view |> element("#design-frame-waiting-lanes") |> render()
        assert html |> Floki.parse_fragment!() |> Floki.find("button, form, a") == []
        assert :binary.match(render(view), "design-comment-control") < :binary.match(render(view), "design-frame-")

        if not picked? do
          assert has_element?(view, "#design-comment-toggle[disabled]")
          assert has_element?(view, "#design-comment-hint", "Pick a design to comment on it.")

          view |> with_target("#plan-stage") |> render_click("toggle_commenting", %{})
          view |> with_target("#plan-stage") |> render_hook("select_element", element)

          assert has_element?(view, "#design-frame-waiting-lanes[data-commenting='false'][data-comments='false']")
          refute has_element?(view, "[data-qa='plan_comment_form']")
          refute has_element?(view, "#design-page-waiting-lanes-" <> "x")
          refute render(view) =~ "comments=1"
        end
      end
    end

    test "an element's box takes an attached picture, saves a comment of it alone, and drops one left waiting", %{
      conn: conn,
      scope: scope,
      task: task,
      pick: pick,
      element: element
    } do
      pick.()
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#design-comment-toggle") |> render_click()
      view |> with_target("#plan-stage") |> render_hook("select_element", element)

      view
      |> file_input("[data-qa='plan_comment_form']", :comment_images, [
        %{name: "lane.png", content: "lane", type: "image/png"}
      ])
      |> render_upload("lane.png")

      assert has_element?(view, "[data-qa='plan_comment_attachments'] [title='lane.png']")

      # A picture removed from the box does not go.
      view |> element("[data-qa='plan_comment_attachments'] [data-qa='image-chip-remove']") |> render_click()
      refute has_element?(view, "[data-qa='plan_comment_attachments']")

      view
      |> file_input("[data-qa='plan_comment_form']", :comment_images, [
        %{name: "lane.png", content: "lane", type: "image/png"}
      ])
      |> render_upload("lane.png")

      view |> form("[data-qa='plan_comment_form']", %{"body" => " "}) |> render_submit()

      assert [%PlanComment{target: :design, body: "", images: [file]}] = Pipeline.list_plan_comments(scope, task)

      assert File.read!(Path.join([task.scratch_path, "attachments", file])) == "lane"
      refute has_element?(view, "[data-qa='plan_comment_form']")

      # Turning commenting off with a picture waiting drops it.
      view |> with_target("#plan-stage") |> render_hook("select_element", element)

      view
      |> file_input("[data-qa='plan_comment_form']", :comment_images, [
        %{name: "again.png", content: "again", type: "image/png"}
      ])
      |> render_upload("again.png")

      view |> element("#design-comment-toggle") |> render_click()
      view |> element("#design-comment-toggle") |> render_click()
      view |> with_target("#plan-stage") |> render_hook("select_element", element)
      refute has_element?(view, "[data-qa='plan_comment_attachments']")
    end

    test "after the pick a clicked element opens the comment box, and saving adds a marker and a row", %{
      conn: conn,
      task: task,
      pick: pick,
      element: element
    } do
      pick.()
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, ~s(iframe[src*="comments=1"]))

      view |> with_target("#plan-stage") |> render_hook("select_element", element)
      refute has_element?(view, "[data-qa='plan_comment_form']")

      view |> element("#design-comment-toggle") |> render_click()
      assert has_element?(view, "#design-comment-toggle[aria-pressed='true']", "Commenting")
      assert has_element?(view, "#design-frame-waiting-lanes[data-commenting='true'].cursor-crosshair")

      view |> with_target("#plan-stage") |> render_hook("select_element", element)
      assert has_element?(view, "#design-frame-waiting-lanes [data-qa='plan_comment_form']", "Group by project")
      assert has_element?(view, "#design-frame-waiting-lanes[data-selected='#group-by-project']")

      view |> element("[data-qa='plan_comment_cancel']") |> render_click()
      refute has_element?(view, "[data-qa='plan_comment_form']")

      view |> with_target("#plan-stage") |> render_hook("select_element", element)
      view |> form("[data-qa='plan_comment_form']", %{"body" => "   "}) |> render_submit()
      assert has_element?(view, "[data-qa='plan_comment_form']")

      view |> form("[data-qa='plan_comment_form']", %{"body" => "Turn this on by default."}) |> render_submit()
      refute has_element?(view, "[data-qa='plan_comment_form']")

      [frame] = view |> render() |> Floki.parse_document!() |> Floki.find("#design-frame-waiting-lanes")

      assert [[%{"number" => 1, "selector" => "#group-by-project", "id" => "pcm_" <> _rest}]] =
               frame |> Floki.attribute("data-markers") |> Enum.map(&Jason.decode!/1)

      view |> element("#plan-comment-tray-fold") |> render_click()
      assert has_element?(view, "#plan-comment-tray [data-qa='plan_comment_row']", "Turn this on by default.")
      assert has_element?(view, "#send-plan-comments", "Send 1")

      view |> with_target("#plan-stage") |> render_hook("stop_commenting", %{})
      assert has_element?(view, "#design-comment-toggle[aria-pressed='false']")
    end

    test "a kept state is taken back after a reload only on the pick while Plan can be messaged", %{
      conn: conn,
      task: task,
      run: run,
      pick: pick,
      element: element
    } do
      kept = %{"commenting" => true, "draft" => Map.merge(element, %{"option_key" => "waiting-lanes", "body" => "Half"})}

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> with_target("#plan-stage") |> render_hook("restore_commenting", kept)
      refute has_element?(view, "[data-qa='plan_comment_form']")
      assert has_element?(view, "#design-frame-waiting-lanes[data-commenting='false']")

      pick.()
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      other = put_in(kept, ["draft", "option_key"], "one-queue")
      view |> with_target("#plan-stage") |> render_hook("restore_commenting", other)
      assert has_element?(view, "#design-frame-waiting-lanes[data-commenting='false']")

      view |> with_target("#plan-stage") |> render_hook("restore_commenting", kept)
      assert has_element?(view, "#design-frame-waiting-lanes[data-commenting='true']")
      assert has_element?(view, "[data-qa='plan_comment_body']", "Half")
      assert has_element?(view, "[data-qa='plan_comment_form']", "Group by project")

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view
      |> with_target("#plan-stage")
      |> render_hook("restore_commenting", %{"commenting" => true, "draft" => nil})

      assert has_element?(view, "#design-frame-waiting-lanes[data-commenting='true']")

      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [conversation_id: nil])
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> with_target("#plan-stage") |> render_hook("restore_commenting", kept)
      assert has_element?(view, "#design-frame-waiting-lanes[data-commenting='false']")
      assert has_element?(view, "#design-comment-toggle[disabled]")
      assert has_element?(view, "#design-comment-hint", "Cannot chat with plan role yet")
    end

    test "an option with web and phone screens opens on Mobile, a row a state, and Web shows the page as today", %{
      conn: conn,
      task: task,
      dir: dir
    } do
      File.write!(
        Path.join(dir, "manifest.json"),
        ~s({"options": [{"key": "waiting-lanes", "title": "Lanes"}, {"key": "one-queue", "title": "One queue"}, {"key": "plain", "title": "Plain"}]})
      )

      File.write!(Path.join(dir, "waiting-lanes.html"), """
      <main data-screen="web">Web</main>
      <div data-screen="ios" data-state="This month"></div><div data-screen="android"></div>
      <div data-screen="ios" data-state="No expenses this month"></div>
      """)

      File.write!(Path.join(dir, "one-queue.html"), ~s(<div data-screen="android" data-state="Empty"></div>))
      File.write!(Path.join(dir, "plain.html"), "<h1>Plain</h1>")
      %{options: [%{html_version: version} | _rest]} = Pipeline.read_design(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#design-screens-mobile[aria-selected='true']")
      assert has_element?(view, "#design-screens-web[aria-selected='false']")
      assert has_element?(view, "#design-frame-waiting-lanes[data-phone-widths='417,432']")
      assert has_element?(view, "#design-row-waiting-lanes-1", "This month")
      assert has_element?(view, "#design-row-waiting-lanes-1", "393 × 852")
      assert has_element?(view, "#design-row-waiting-lanes-1", "412 × 915")
      assert has_element?(view, "#design-row-waiting-lanes-1 iframe[src$='#ios-1'][loading='lazy']")
      assert has_element?(view, "#design-row-waiting-lanes-1 iframe[src$='#android-1']")
      assert has_element?(view, "#design-row-waiting-lanes-2", "No expenses this month")
      assert has_element?(view, "#design-row-waiting-lanes-2 iframe[src$='#ios-2']")
      refute has_element?(view, "#design-row-waiting-lanes-2", "Android")
      refute has_element?(view, "#design-screen-waiting-lanes-page")

      view |> element("#design-screens-web") |> render_click()
      assert has_element?(view, "#design-screens-web[aria-selected='true']")
      assert has_element?(view, "#design-screen-waiting-lanes-page iframe#design-page-waiting-lanes-#{version}")
      refute has_element?(view, "[data-qa='design_row']")
      refute has_element?(view, "iframe[src*='#']")

      view |> with_target("#plan-stage") |> render_click("show_screens", %{"view" => "tablet"})
      assert has_element?(view, "#design-screens-web[aria-selected='true']")

      # Only an option with both has the switch.
      view |> element("#design-tab-one-queue") |> render_click()
      refute has_element?(view, "#design-screens")
      assert has_element?(view, "#design-frame-one-queue[data-phone-widths='432']")
      assert has_element?(view, "#design-row-one-queue-1", "Empty")
      assert has_element?(view, "#design-row-one-queue-1 iframe[src$='#android-1']")
      refute has_element?(view, "#design-screen-one-queue-page")

      view |> element("#design-tab-plain") |> render_click()
      refute has_element?(view, "#design-screens")
      refute has_element?(view, "[data-qa='design_row']")
      assert has_element?(view, "#design-screen-plain-page iframe[id^='design-page-plain-']")
      refute has_element?(view, "iframe[src*='#']")

      # Another option opens on Mobile again.
      view |> element("#design-tab-waiting-lanes") |> render_click()
      assert has_element?(view, "#design-screens-mobile[aria-selected='true']")
    end

    test "on the pick, an element clicked in a phone opens its box in that phone, and Plan gets its selector", %{
      conn: conn,
      task: task,
      dir: dir,
      pick: pick,
      element: element
    } do
      pick.()

      File.write!(Path.join(dir, "waiting-lanes.html"), """
      <main data-screen="web">Web</main>
      <div data-screen="ios" data-state="This month"><div id="ios-row">Restaurant Depot</div></div>
      <div data-screen="android" data-state="This month"></div>
      """)

      row = %{element | "selector" => "#ios-row", "text" => "Restaurant Depot", "tag" => "div", "x" => 40, "y" => 200}
      row = Map.merge(row, %{"height" => 72, "frame" => "ios-1"})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#design-comment-toggle") |> render_click()
      assert has_element?(view, "#design-screen-waiting-lanes-ios-1.ring-2")

      view |> with_target("#plan-stage") |> render_hook("select_element", row)
      box = view |> element("#design-screen-waiting-lanes-ios-1 [data-qa='plan_comment_form']") |> render()
      assert box =~ "Restaurant Depot"
      assert box =~ "left: clamp(8px, 9.592%, calc(100% - min(320px, calc(100% - 16px)) - 8px))"
      assert box =~ "top: min(calc(31.05% + 10px), calc(100% - 136px))"
      refute has_element?(view, "#design-screen-waiting-lanes-android-1 [data-qa='plan_comment_form']")

      view |> with_target("#plan-stage") |> render_hook("select_element", %{row | "y" => 600})

      assert view |> element("[data-qa='plan_comment_form']") |> render() =~
               "bottom: min(calc(31.507% + 10px), calc(100% - 136px))"

      view |> with_target("#plan-stage") |> render_hook("select_element", %{row | "y" => 0, "height" => 876})

      assert view |> element("[data-qa='plan_comment_form']") |> render() =~
               "top: min(calc(0.0% + 10px), calc(100% - 136px))"

      # A frame the option lacks is the page, which Web shows.
      view |> with_target("#plan-stage") |> render_hook("select_element", %{row | "frame" => "android-9"})
      refute has_element?(view, "[data-qa='plan_comment_form']")
      view |> element("#design-screens-web") |> render_click()
      assert has_element?(view, "#design-screen-waiting-lanes-page [data-qa='plan_comment_form']")

      view |> element("#design-screens-mobile") |> render_click()
      view |> with_target("#plan-stage") |> render_hook("select_element", row)

      view
      |> form("#design-screen-waiting-lanes-ios-1 [data-qa='plan_comment_form']", %{"body" => "Needs receipt first."})
      |> render_submit()

      refute has_element?(view, "[data-qa='plan_comment_form']")

      expect(Tools, :start_os_process, fn %Run{} = spawned, ["-p", prompt | _rest] ->
        assert prompt =~ "#ios-row"
        assert prompt =~ "Needs receipt first."
        {:ok, %OsProcess{run: spawned}}
      end)

      view |> element("#plan-comment-tray-fold") |> render_click()
      view |> element("#send-plan-comments") |> render_click()
    end

    test "a kept draft opens the view that holds its frame, or the page, or a phone-only option's first phone", %{
      conn: conn,
      task: task,
      dir: dir,
      pick: pick,
      element: element
    } do
      pick.()

      File.write!(Path.join(dir, "waiting-lanes.html"), """
      <main data-screen="web"><label id="group-by-project">Group by project</label></main>
      <div data-screen="ios"></div><div data-screen="android"></div>
      """)

      kept = %{"commenting" => true, "draft" => Map.put(element, "option_key", "waiting-lanes")}

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#design-screens-mobile[aria-selected='true']")
      view |> with_target("#plan-stage") |> render_hook("restore_commenting", kept)
      assert has_element?(view, "#design-screens-web[aria-selected='true']")
      assert has_element?(view, "#design-screen-waiting-lanes-page [data-qa='plan_comment_form']", "Group by project")

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      on_android = put_in(kept, ["draft", "frame"], "android-1")
      view |> with_target("#plan-stage") |> render_hook("restore_commenting", on_android)
      assert has_element?(view, "#design-screens-mobile[aria-selected='true']")
      assert has_element?(view, "#design-screen-waiting-lanes-android-1 [data-qa='plan_comment_form']")

      File.write!(Path.join(dir, "waiting-lanes.html"), ~s(<div data-screen="ios"></div><div data-screen="ios"></div>))
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      on_page = put_in(kept, ["draft", "frame"], "page")
      view |> with_target("#plan-stage") |> render_hook("restore_commenting", on_page)
      refute has_element?(view, "#design-screens")
      assert has_element?(view, "#design-screen-waiting-lanes-ios-1 [data-qa='plan_comment_form']")
    end

    test "unsent comments are read again on a fresh mount, and another person never sees them", %{
      conn: conn,
      task: task,
      scope: scope,
      run: run,
      pick: pick,
      element: element
    } do
      pick.()

      {:ok, %{id: id}} =
        Pipeline.create_plan_comment(scope, run, %{
          target: :design,
          option_key: "waiting-lanes",
          selector: element["selector"],
          element_text: element["text"],
          element_tag: element["tag"],
          capture: %{html: element["html"], width: 160, height: 20},
          body: "Turn this on by default."
        })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#plan-comment-tray-count", "1")
      view |> element("#plan-comment-tray-fold") |> render_click()
      assert has_element?(view, "#plan-comment-#{id}")
      assert render(view) =~ id

      {:ok, someone} =
        Users.register_oauth_user(%{github_id: "gh_task_live_pcm", login: "someone_pcm", email: "pcm@example.com"})

      {:ok, someone} = Users.update_user(system_scope(), someone, %{project_ids: [task.project_id]})
      assert {:ok, theirs, _html} = live(log_in_user(build_conn(), someone), ~p"/tasks/#{task.id}")
      refute has_element?(theirs, "#plan-comment-tray")
      refute render(theirs) =~ id

      view |> element("#send-plan-comments") |> render_click()
      _settled = render(theirs)
      refute has_element?(theirs, "#plan-comment-tray")
      refute has_element?(theirs, ~s(#design-frame-waiting-lanes[data-markers*="#{id}"]))
    end

    test "Send posts one message that reads as a card, and every tab of the author's empties without a reload", %{
      conn: conn,
      task: task,
      scope: scope,
      run: run,
      pick: pick,
      element: element
    } do
      pick.()

      attrs = %{
        target: :design,
        option_key: "waiting-lanes",
        selector: element["selector"],
        element_text: element["text"],
        element_tag: element["tag"],
        capture: %{html: element["html"], width: 160, height: 20},
        body: "Turn this on by default."
      }

      {:ok, _first} = Pipeline.create_plan_comment(scope, run, attrs)
      {:ok, %{id: gone_id}} = Pipeline.create_plan_comment(scope, run, %{attrs | selector: "#gone", body: "This went."})

      assert {:ok, one, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, two, _html} = live(conn, ~p"/tasks/#{task.id}")

      for view <- [one, two], do: view |> element("#plan-comment-tray-fold") |> render_click()
      one |> with_target("#conversation-tab-root") |> render_hook("plan_comment_anchors", %{"missing" => [gone_id]})
      assert has_element?(one, "#plan-comment-#{gone_id}[data-found='false']", "No longer found")
      assert has_element?(two, "#plan-comment-#{gone_id}[data-found='true']")

      one |> element("#send-plan-comments") |> render_click()

      for view <- [one, two] do
        _settled = render(view)
        refute has_element?(view, "#plan-comment-tray")
        [frame] = view |> render() |> Floki.parse_document!() |> Floki.find("#design-frame-waiting-lanes")
        assert Floki.attribute(frame, "data-markers") == ["[]"]
      end

      two |> with_target("#conversation-tab-root") |> render_click("send_plan_comments", %{})

      assert has_element?(one, "[data-qa='plan_comment_card']", "2 comments on the design")
      assert has_element?(one, "[data-qa='plan_comment_card']", "This went.")
      assert Enum.count(Pipeline.list_run_events(run), &(&1.line =~ "comments on the design")) == 1
    end

    test "a round queued on a working Plan and then cancelled comes back to the tray, unlearned", %{
      conn: conn,
      task: task,
      scope: scope,
      run: run,
      pick: pick,
      element: element
    } do
      pick.()

      {:ok, %{id: id}} =
        Pipeline.create_plan_comment(scope, run, %{
          target: :design,
          option_key: "waiting-lanes",
          selector: element["selector"],
          element_text: element["text"],
          element_tag: element["tag"],
          capture: %{html: element["html"], width: 160, height: 20},
          body: "Turn this on by default."
        })

      # The queued round waits in the composer, which only the conversation beside the plan has.
      {:ok, _running} = Pipeline.update_run(run, %{status: :running})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      view |> element("#plan-comment-tray-fold") |> render_click()
      assert has_element?(view, "#plan-comment-tray-hint", "Plan is working.")

      view |> element("#send-plan-comments") |> render_click()
      refute has_element?(view, "#plan-comment-tray")
      assert has_element?(view, "#queued-banner", "1 comment on the design")

      view |> element("#cancel-queued-message") |> render_click()

      assert has_element?(view, "#plan-comment-#{id}", "Turn this on by default.")
      refute has_element?(view, "#queued-banner")
      assert view |> element("#chat-input") |> render() =~ ~r{<textarea[^>]*></textarea>}
      assert [] = Repo.all(from o in Rail.Learnings.Schemas.Observation, where: o.task_id == ^task.id)
    end

    test "the tray opens folded, and Remove takes a row and its marker away, also once the element is no longer found", %{
      conn: conn,
      task: task,
      scope: scope,
      run: run,
      pick: pick
    } do
      pick.()

      {:ok, %{id: id}} =
        Pipeline.create_plan_comment(scope, run, %{
          target: :design,
          option_key: "waiting-lanes",
          selector: "#gone",
          element_text: "",
          element_tag: "div",
          capture: %{html: "<div></div>", width: 10, height: 10},
          body: "Gone."
        })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> with_target("#conversation-tab-root") |> render_hook("plan_comment_anchors", %{"missing" => [id]})
      view |> with_target("#conversation-tab-root") |> render_hook("plan_comment_anchors", %{"missing" => "nonsense"})

      # Folded, the tray is its count and Send; the fold opens it to the rows and closes it again.
      assert has_element?(view, "#plan-comment-tray-fold[aria-expanded='false']")
      assert has_element?(view, "#plan-comment-tray-count", "1")
      assert has_element?(view, "#send-plan-comments", "Send 1")
      refute has_element?(view, "#plan-comment-#{id}")

      view |> element("#plan-comment-tray-fold") |> render_click()
      assert has_element?(view, "#plan-comment-tray-fold[aria-expanded='true']")
      assert has_element?(view, "#plan-comment-#{id}", "No longer found")

      view |> element("#plan-comment-tray-fold") |> render_click()
      refute has_element?(view, "#plan-comment-#{id}")
      view |> element("#plan-comment-tray-fold") |> render_click()

      view |> element("#remove-plan-comment-#{id}") |> render_click()
      refute has_element?(view, "#plan-comment-tray")
      assert Pipeline.list_plan_comments(scope, task) == []
      view |> with_target("#conversation-tab-root") |> render_click("remove_plan_comment", %{"id" => id})
    end

    # The approved plan is what Engineer builds from, so there is no conversation left to comment through.
    test "with the task at Engineer, the Plan item reads as approved, Plan's conversation closed and comments off", %{
      conn: conn,
      task: task,
      pick: pick
    } do
      pick.()

      {:ok, _plan} =
        Pipeline.save_plan(task, %{title: "A ticket", description: "Body.", plan: @plan, design: "waiting-lanes"})

      {:ok, task} = Pipeline.update_task(task, %{stage: :engineer})
      Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [approved_at: DateTime.utc_now()])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      refute has_element?(view, "#send-plan-comments")
      assert has_element?(view, "#design-comment-toggle[disabled]")

      assert has_element?(
               view,
               "#plan-stage",
               "The plan is approved, so the design takes comments again once the round is under review."
             )

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan&agent=plan")
      assert has_element?(view, "#conversation-closed", "Only Plan, and then the review agent, take messages.")
      refute has_element?(view, "#chat-input")
    end

    # Once the round is under review a comment on the design asks the review agent for a change to it.
    test "under review, a comment on the design goes to the review agent", %{
      conn: conn,
      task: task,
      scope: scope,
      run: run,
      pick: pick,
      element: element
    } do
      pick.()

      {:ok, _plan} =
        Pipeline.save_plan(task, %{title: "A ticket", description: "Body.", plan: @plan, design: "waiting-lanes"})

      {:ok, task} = Pipeline.update_task(task, %{stage: :review})
      Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [approved_at: DateTime.utc_now()])
      {:ok, lead} = Roles.get_role(project_id: task.project_id, stage: :review_lead)

      {:ok, %Run{id: lead_id}} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: lead.id,
          status: :finished,
          conversation_id: "sess_tlv_design_review",
          started_at: DateTime.utc_now()
        })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      refute has_element?(view, "#design-comment-toggle[disabled]")

      {:ok, _comment} =
        Pipeline.create_plan_comment(scope, run, %{
          target: :design,
          option_key: "waiting-lanes",
          selector: element["selector"],
          element_text: element["text"],
          element_tag: element["tag"],
          capture: %{html: element["html"], width: 160, height: 20},
          body: "Make it a menu."
        })

      _settled = render(view)

      expect(Tools, :start_os_process, fn %Run{id: ^lead_id} = spawned, ["-p", prompt | _rest] ->
        assert prompt =~ "Make it a menu."
        {:ok, %OsProcess{run: spawned}}
      end)

      view |> element("#send-plan-comments") |> render_click()
    end

    test "a comment the design or the chat moved under says why it was not saved", %{
      conn: conn,
      task: task,
      run: run,
      dir: dir,
      pick: pick,
      element: element
    } do
      pick.()
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#design-comment-toggle") |> render_click()
      view |> with_target("#plan-stage") |> render_hook("select_element", element)
      view |> with_target("#plan-stage") |> render_hook("select_element", %{"selector" => 7})
      assert has_element?(view, "[data-qa='plan_comment_form']", "Group by project")
      view |> form("[data-qa='plan_comment_form']", %{"body" => "Typing"}) |> render_change()

      low = %{element | "y" => 900, "height" => 60}
      view |> with_target("#plan-stage") |> render_hook("select_element", low)

      assert view |> element("[data-qa='plan_comment_form']") |> render() =~
               "bottom: min(calc(16.667% + 10px), calc(100% - 136px))"

      # An element covering the frame from its top has no room above or below, so the box opens inside it.
      tall = %{element | "y" => 0, "height" => 1080}
      view |> with_target("#plan-stage") |> render_hook("select_element", tall)
      style = view |> element("[data-qa='plan_comment_form']") |> render()
      assert style =~ "top: min(calc(0.0% + 10px), calc(100% - 136px))"
      refute style =~ "bottom:"

      scrolled = %{element | "y" => -400, "height" => 1300}
      view |> with_target("#plan-stage") |> render_hook("select_element", scrolled)

      assert view |> element("[data-qa='plan_comment_form']") |> render() =~
               "top: min(calc(0.0% + 10px), calc(100% - 136px))"

      view |> with_target("#plan-stage") |> render_hook("select_element", element)

      assert view |> element("[data-qa='plan_comment_form']") |> render() =~
               "top: min(calc(10.185% + 10px), calc(100% - 136px))"

      File.write!(
        Path.join(dir, "manifest.json"),
        ~s({"options": [{"key": "waiting-lanes", "title": "Lanes"}, {"key": "one-queue", "title": "One queue"}]})
      )

      File.write!(Path.join(dir, "picked"), "one-queue")
      view |> form("[data-qa='plan_comment_form']", %{"body" => "Moved under me."}) |> render_submit()
      assert has_element?(view, "#plan-error", "Only the picked design takes comments.")

      File.write!(Path.join(dir, "picked"), "waiting-lanes")
      _reread = render(view)
      view |> with_target("#plan-stage") |> render_hook("select_element", element)
      File.rm!(Path.join(dir, "picked"))
      view |> form("[data-qa='plan_comment_form']", %{"body" => "Unpicked under me."}) |> render_submit()
      assert has_element?(view, "#plan-error", "Pick a design to comment on it.")

      # A page opened once the pick is back can comment again.
      File.write!(Path.join(dir, "picked"), "waiting-lanes")
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#design-comment-toggle") |> render_click()
      view |> with_target("#plan-stage") |> render_hook("select_element", element)
      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [conversation_id: nil])
      view |> form("[data-qa='plan_comment_form']", %{"body" => "Too late."}) |> render_submit()

      assert has_element?(view, "#plan-error", "Plan cannot be messaged yet.")
      refute has_element?(view, "[data-qa='plan_comment_form']")
      view |> with_target("#plan-stage") |> render_click("save_plan_comment", %{"body" => "No box."})
      view |> with_target("#plan-stage") |> render_click("change_plan_comment", %{"body" => "No box."})
    end
  end

  describe "comments on the ticket and the plan" do
    setup %{task: task, run: run} do
      # Git is only ever asked through Rail.Git, so the worktree is a directory, on a branch git cannot read.
      worktree = Path.join(task.scratch_path, "worktree")
      Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
      {:ok, task} = Pipeline.update_task(task, %{worktree_path: worktree})

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      {:ok, run} = Pipeline.update_run(run, %{conversation_id: "sess_document_comments"})
      dir = Path.join(task.scratch_path, "design")
      File.mkdir_p!(dir)
      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      stub(Git, :get_or_create_worktree, fn _project, task -> {:ok, task.worktree_path} end)

      File.write!(Path.join(dir, "waiting-lanes.html"), ~s(<label id="group-by-project">Group by project</label>))
      File.write!(Path.join(dir, "waiting-lanes.png"), "png bytes")
      File.write!(Path.join(dir, "manifest.json"), ~s({"options": [{"key": "waiting-lanes", "title": "Lanes"}]}))
      File.write!(Path.join(dir, "picked"), "waiting-lanes")

      description = """
      QA starts recording at first paint.

      ## Acceptance criteria

      - A recording starts on the loaded page.
      - A page that never goes idle starts after 10 seconds.

      | Page | Cap |
      |------|-----|
      | Overview | 5 s |

      ```
      settle_cap_ms: 10_000
      ```
      """

      {:ok, _ticket} =
        Pipeline.save_plan(task, %{title: "Recordings settle", description: description, priority: :medium, estimate: 3})

      {:ok, _plan} = Pipeline.save_plan(task, %{plan: sheet_plan(), design: "waiting-lanes"})

      design = %{
        target: :design,
        option_key: "waiting-lanes",
        selector: "#group-by-project",
        element_text: "Group by project",
        element_tag: "label",
        capture: %{html: ~s(<label id="group-by-project">Group by project</label>), width: 160, height: 20},
        body: "Name the request."
      }

      key = fn label ->
        Enum.find(build_document_blocks(description), &(&1.label == label)).key
      end

      %{task: task, run: run, design: design, description: description, key: key}
    end

    test "the title, priority, estimate and every line draw a +, only the design a Comment control, and a resave changing a commented paragraph moves its comment to the top, changed, leaving the others",
         %{conn: conn, task: task, key: key, description: description} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      labels =
        view
        |> render()
        |> Floki.parse_document!()
        |> Floki.attribute("#plan-ticket [data-qa='line_comment_add']", "aria-label")

      assert labels == [
               "Comment on Title",
               "Comment on Priority",
               "Comment on Estimate",
               "Comment on Paragraph 1",
               "Comment on Heading 1",
               "Comment on Criterion 1",
               "Comment on Criterion 2",
               "Comment on Table header",
               "Comment on Table row 1",
               "Comment on Code line 1"
             ]

      assert has_element?(view, "#plan-ticket-priority", "Medium")
      assert has_element?(view, "#plan-ticket-estimate", "3 Points")
      refute has_element?(view, "#plan-section-ticket #design-comment-toggle")

      assert has_element?(view, "#plan-sheet button[aria-label='Comment on Approach']")
      assert has_element?(view, "#plan-sheet button[aria-label='Comment on File 1']")
      refute has_element?(view, "#plan-section-plan #design-comment-toggle")
      assert has_element?(view, "#plan-section-design #design-comment-toggle")

      view |> element("#line-ticket-#{key.("Paragraph 1")} [data-qa='line_comment_add']") |> render_click()
      view |> form("[data-qa='document_comment_form']", %{"body" => "Say which pages."}) |> render_submit()
      view |> element("#line-ticket-#{key.("Criterion 1")} [data-qa='line_comment_add']") |> render_click()
      view |> form("[data-qa='document_comment_form']", %{"body" => "Kept."}) |> render_submit()

      {:ok, _ticket} =
        Pipeline.save_plan(task, %{
          title: "Recordings settle",
          description: String.replace(description, "at first paint", "the moment the browser paints")
        })

      _settled = render(view)
      _settled = render(view)

      assert has_element?(view, "#ticket-changed-comments [data-lifted='true']", "Say which pages.")
      assert has_element?(view, "#ticket-changed-comments [data-qa='document_comment_quote']", "at first paint")
      assert has_element?(view, "#line-ticket-#{key.("Criterion 1")} + [data-qa='line_comments']", "Kept.")
      view |> element("#plan-comment-tray-fold") |> render_click()
      assert has_element?(view, "#plan-comment-tray [data-qa='plan_comment_changed']")
      assert has_element?(view, "#plan-comment-tray [data-qa='plan_comment_row'][data-found='false']", "Paragraph 1")
    end

    test "after a design comment, a comment on a criterion is card 2 under it and 2 in the tray, a second stacks as 3,
          and a teammate sees their own + but none of it",
         %{conn: conn, task: task, scope: scope, run: run, design: design, key: key} do
      {:ok, _design} = Pipeline.create_plan_comment(scope, run, design)
      criterion = key.("Criterion 2")

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#line-ticket-#{criterion} [data-qa='line_comment_add']") |> render_click()

      assert has_element?(
               view,
               "#line-ticket-#{criterion} + [data-qa='line_comments'] form[data-qa='document_comment_form']"
             )

      view |> form("[data-qa='document_comment_form']", %{"body" => "  "}) |> render_submit()
      assert has_element?(view, "[data-qa='document_comment_form']")

      view |> form("[data-qa='document_comment_form']", %{"body" => "Make it 5."}) |> render_submit()
      refute has_element?(view, "[data-qa='document_comment_form']")

      under = "#line-ticket-#{criterion} + [data-qa='line_comments']"
      assert has_element?(view, "#{under} [data-qa='document_comment_number'][aria-label='Comment 2']")
      view |> element("#plan-comment-tray-fold") |> render_click()
      assert has_element?(view, "#plan-comment-tray [data-qa='plan_comment_row']:nth-child(2)", "Criterion 2")

      view |> element("#line-ticket-#{criterion} [data-qa='line_comment_add']") |> render_click()
      view |> form("[data-qa='document_comment_form']", %{"body" => "And say so."}) |> render_submit()
      assert has_element?(view, "#{under} [data-qa='document_comment']:nth-child(2) [aria-label='Comment 3']")

      assert has_element?(view, "#design-comment-toggle")

      {:ok, someone} =
        Users.register_oauth_user(%{github_id: "gh_task_live_doc", login: "someone_doc", email: "doc@example.com"})

      {:ok, someone} = Users.update_user(system_scope(), someone, %{project_ids: [task.project_id]})
      assert {:ok, theirs, _html} = live(log_in_user(build_conn(), someone), ~p"/tasks/#{task.id}")
      assert has_element?(theirs, "#line-ticket-#{criterion} [data-qa='line_comment_add']")
      refute has_element?(theirs, "[data-qa='document_comment']")
      refute has_element?(theirs, "#plan-comment-tray")
    end

    test "one Send posts one card grouped under the design, the ticket and the plan, and every tab empties", %{
      conn: conn,
      task: task,
      scope: scope,
      run: run,
      design: design,
      key: key
    } do
      {:ok, _design} = Pipeline.create_plan_comment(scope, run, design)

      assert {:ok, one, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, two, _html} = live(conn, ~p"/tasks/#{task.id}")
      one |> element("#line-ticket-#{key.("Criterion 1")} [data-qa='line_comment_add']") |> render_click()
      one |> form("[data-qa='document_comment_form']", %{"body" => "Which page?"}) |> render_submit()
      one |> element("#plan-sheet button[aria-label='Comment on File 1']") |> render_click()
      one |> form("[data-qa='document_comment_form']", %{"body" => "Wait on page-loading-stop."}) |> render_submit()
      one |> element("#plan-sheet button[aria-label='Comment on File 1, sketch line 2']") |> render_click()
      one |> form("[data-qa='document_comment_form']", %{"body" => "Through EnterStage?"}) |> render_submit()
      one |> element("#plan-sheet button[aria-label='Comment on Criterion 1']") |> render_click()
      one |> form("[data-qa='document_comment_form']", %{"body" => "And the second criterion?"}) |> render_submit()

      _settled = render(two)
      assert has_element?(two, "#plan-sheet [data-qa='document_comment']", "Wait on page-loading-stop.")

      assert has_element?(
               two,
               "#plan-card-1 [data-qa='plan_card_sketch'][open] [data-qa='document_comment']",
               "Through EnterStage?"
             )

      one |> element("#send-plan-comments") |> render_click()

      for view <- [one, two] do
        _settled = render(view)
        refute has_element?(view, "#plan-comment-tray")
        refute has_element?(view, "[data-qa='document_comment']")
      end

      assert has_element?(one, "[data-qa='plan_comment_card']", "5 comments on the design, the ticket and the plan")
      assert has_element?(one, "[data-qa='plan_comment_card']", "Which page?")

      sent = run |> Pipeline.list_run_events() |> Enum.map_join("\n", & &1.line)
      assert sent =~ "File 1, sketch line 2"
      assert sent =~ "1 | send_back_to_architect.ex | send_back_to_architect_test.exs"
    end

    test "typing in a line's box keeps it, Remove on a card takes it away, and a box Plan can no longer take closes, or says why once saved",
         %{conn: conn, task: task, run: run, key: key} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#line-ticket-#{key.("Criterion 1")} [data-qa='line_comment_add']") |> render_click()
      view |> form("[data-qa='document_comment_form']", %{"body" => "Half a"}) |> render_change()
      assert has_element?(view, "[data-qa='document_comment_body']", "Half a")

      view |> form("[data-qa='document_comment_form']", %{"body" => "Gone soon."}) |> render_submit()
      view |> element("[data-qa='document_comment_remove']") |> render_click()
      refute has_element?(view, "[data-qa='document_comment']")
      refute has_element?(view, "#plan-comment-tray")

      view |> with_target("#plan-stage") |> render_click("remove_plan_comment", %{"id" => "pcm_already_gone"})
      refute has_element?(view, "[data-qa='document_comment']")

      for add <- [
            "#line-ticket-#{key.("Criterion 1")} [data-qa='line_comment_add']",
            "#plan-sheet button[aria-label='Comment on Approach']"
          ] do
        view |> element(add) |> render_click()
        assert has_element?(view, "[data-qa='document_comment_form']")

        Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [conversation_id: nil])
        send(view.pid, {:pipeline_changed, task.id})
        refute has_element?(view, "[data-qa='document_comment_form']")
        Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [conversation_id: "sess_document_comments"])
        send(view.pid, {:pipeline_changed, task.id})
      end

      # A box the page has not heard is gone says why once its comment is saved.
      view |> element("#line-ticket-#{key.("Criterion 1")} [data-qa='line_comment_add']") |> render_click()
      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [conversation_id: nil])

      view |> form("[data-qa='document_comment_form']", %{"body" => "Too late."}) |> render_submit()

      assert has_element?(view, "#plan-error", "Plan cannot be messaged yet.")
      refute has_element?(view, "[data-qa='document_comment_form']")
    end

    test "Edit changes a comment's text on its card and in the tray, and a blank text keeps the box open", %{
      conn: conn,
      task: task,
      scope: scope,
      run: run,
      design: design,
      key: key
    } do
      {:ok, design_comment} = Pipeline.create_plan_comment(scope, run, design)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#line-ticket-#{key.("Criterion 1")} [data-qa='line_comment_add']") |> render_click()
      view |> form("[data-qa='document_comment_form']", %{"body" => "Which page?"}) |> render_submit()
      [%PlanComment{id: id}] = scope |> Pipeline.list_plan_comments(task) |> Enum.reject(&(&1.id == design_comment.id))
      card = "#document-comment-#{id}"

      view |> element("#{card} [data-qa='comment_edit']") |> render_click()
      assert has_element?(view, "#{card} [data-qa='comment_edit_body']", "Which page?")
      view |> form("#{card} [data-qa='comment_edit_form']", %{"body" => "  "}) |> render_submit()
      # The box hears how its save went once the page has saved it.
      _settled = render(view)
      assert has_element?(view, "#{card} [data-qa='comment_edit_form']")
      view |> element("#{card} [data-qa='comment_edit_cancel']") |> render_click()
      refute has_element?(view, "#{card} [data-qa='comment_edit_form']")
      assert has_element?(view, card, "Which page?")

      view |> element("#{card} [data-qa='comment_edit']") |> render_click()
      view |> form("#{card} [data-qa='comment_edit_form']", %{"body" => "Which page, the"}) |> render_change()
      assert has_element?(view, "#{card} [data-qa='comment_edit_body']", "Which page, the")
      view |> form("#{card} [data-qa='comment_edit_form']", %{"body" => "Which page, the list?"}) |> render_submit()
      _settled = render(view)
      refute has_element?(view, "#{card} [data-qa='comment_edit_form']")
      assert has_element?(view, card, "Which page, the list?")
      view |> element("#plan-comment-tray-fold") |> render_click()
      assert has_element?(view, "#plan-comment-#{id}", "Which page, the list?")

      # A design comment is drawn only in the tray, so it is edited there.
      row = "#plan-comment-#{design_comment.id}"
      view |> element("#{row} [data-qa='comment_edit']") |> render_click()
      view |> form("#{row} [data-qa='comment_edit_form']", %{"body" => "Off by default."}) |> render_submit()
      _settled = render(view)
      refute has_element?(view, "#{row} [data-qa='comment_edit_form']")
      assert has_element?(view, row, "Off by default.")
      assert Repo.get!(PlanComment, design_comment.id).body == "Off by default."

      # Sent from another tab while the box was open, it keeps the text it was sent with, and the box closes.
      view |> element("#{card} [data-qa='comment_edit']") |> render_click()
      Repo.update_all(from(c in PlanComment, where: c.id == ^id), set: [status: :sent])
      view |> form("#{card} [data-qa='comment_edit_form']", %{"body" => "Too late."}) |> render_submit()
      _settled = render(view)
      refute has_element?(view, "#{card} [data-qa='comment_edit_form']")
      assert Repo.get!(PlanComment, id).body == "Which page, the list?"
    end

    test "with no conversation no line offers a +, and the tray keeps its comments without Send", %{
      conn: conn,
      task: task,
      scope: scope,
      run: run,
      design: design
    } do
      {:ok, _design} = Pipeline.create_plan_comment(scope, run, design)
      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [conversation_id: nil])
      {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Recordings settle", description: "Short.", estimate: 1})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#plan-ticket-estimate", "1 Point")
      refute has_element?(view, "[data-qa='line_comment_add']")
      assert has_element?(view, "#plan-comment-tray")
      refute has_element?(view, "#send-plan-comments")

      view |> with_target("#plan-stage") |> render_click("open_document_comment", %{"doc" => "ticket", "key" => "x"})
      refute has_element?(view, "[data-qa='document_comment_form']")
    end

    test "after approval no line of the ticket or the plan offers a +, and the tray is gone with the composer", %{
      conn: conn,
      task: task,
      scope: scope,
      run: run,
      design: design
    } do
      {:ok, _design} = Pipeline.create_plan_comment(scope, run, design)
      {:ok, task} = Pipeline.update_task(task, %{stage: :engineer})
      Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [approved_at: DateTime.utc_now()])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      refute has_element?(view, "[data-qa='line_comment_add']")
      refute has_element?(view, "[data-qa='line_comment_add']")
      refute has_element?(view, "#plan-comment-tray")

      view |> with_target("#plan-stage") |> render_click("open_document_comment", %{"doc" => "plan", "key" => "x"})
      refute has_element?(view, "[data-qa='document_comment_form']")
    end
  end

  describe "the engineer stage" do
    setup %{project: project, task: task} do
      {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)

      # Git is only ever asked through Rail.Git, so the worktree is a directory holding two patches the stubs
      # answer from: branch.diff, what the branch changed against main, uncommitted work included, and
      # uncommitted.diff, that work alone. A test moves the worktree on by writing one. It starts where a
      # finished round leaves it: one commit, committed and pushed.
      repo = Path.join(task.scratch_path, "worktree")
      File.mkdir_p!(repo)

      File.write!(Path.join(repo, "branch.diff"), """
      diff --git a/shipped.ex b/shipped.ex
      new file mode 100644
      --- /dev/null
      +++ b/shipped.ex
      @@ -0,0 +1 @@
      +committed
      """)

      File.write!(Path.join(repo, "uncommitted.diff"), "")

      commit = %{
        sha: String.duplicate("a", 40),
        short_sha: "aaaaaaa",
        parent: String.duplicate("0", 40),
        subject: "the engineer's work",
        at: DateTime.utc_now(),
        label: nil,
        merge?: false,
        main?: false,
        merged: nil,
        conflicts: [],
        files: 1,
        additions: 1,
        deletions: 0
      }

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: "aaaaaaa", commits: [commit], files: 1, additions: 1, deletions: 0}
      end)

      # Rows come back unhighlighted, which the pane draws as their text.
      stub(Git, :load_diff, fn scope, task, filter, _previous ->
        viewed = Git.list_viewed_files(scope, task, :diff)

        patch =
          File.read!(
            Path.join(task.worktree_path, if(filter == :uncommitted, do: "uncommitted.diff", else: "branch.diff"))
          )

        {:ok,
         for file <- parse_diff(patch) do
           rows = Enum.map(file.rows, &Map.put(&1, :html, nil))
           Map.merge(file, %{rows: rows, viewed?: viewed[file.path] == file.digest})
         end}
      end)

      stub(Git, :branch_fingerprint, fn %{worktree_path: worktree_path} ->
        :erlang.phash2(for patch <- ["branch.diff", "uncommitted.diff"], do: File.read!(Path.join(worktree_path, patch)))
      end)

      stub(Git, :worktree_dirty?, fn %{worktree_path: worktree_path} ->
        File.read!(Path.join(worktree_path, "uncommitted.diff")) != ""
      end)

      stub(Git, :branch_unpushed?, fn _worktree_path -> false end)

      {:ok, task} = Pipeline.update_task(task, %{stage: :engineer, worktree_path: repo})

      # Every push opens the task's pull request if it has none.
      Req.Test.stub(Client, fn conn ->
        case {conn.method, conn.request_path} do
          {"POST", "/app/installations/" <> _id} ->
            Req.Test.json(conn, %{"token" => "ghs_token"})

          {"GET", _pulls} ->
            Req.Test.json(conn, [])

          {"POST", _pulls} ->
            conn
            |> Plug.Conn.put_status(201)
            |> Req.Test.json(%{"number" => 7, "html_url" => "https://github.com/org/repo/pull/7", "draft" => true})
        end
      end)

      {:ok, engineer_run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: role.id,
          status: :finished,
          stage_outcome: :done,
          conversation_id: "sess_engineer_stage",
          started_at: DateTime.utc_now()
        })

      %{task: task, role: role, engineer_run: engineer_run, repo: repo}
    end

    # The engineer takes no messages, but a round it asks is answered on its record beside the plan.
    test "a round asked through the tool shows no card while the turn runs, then takes the closed note's place", %{
      conn: conn,
      task: task,
      engineer_run: run
    } do
      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      stub(Git, :get_or_create_worktree, fn _project, task -> {:ok, task.worktree_path} end)
      {:ok, running} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})

      os_process =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: task.id,
          stream_path: Path.join(task.scratch_path, "ask.ndjson"),
          status: :running,
          started_at: DateTime.utc_now()
        })

      {:ok, _asked} =
        Pipeline.ask_questions(running, [
          %{"prompt" => "Which database?", "options" => ["Postgres", "SQLite"]},
          %{"prompt" => "Behind a flag?"}
        ])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan&agent=engineer")
      assert has_element?(view, "#conversation-closed")
      refute has_element?(view, "[data-qa='question-card']")

      {:ok, _settled} = Pipeline.run_finished(os_process, %{exit_code: 0})
      send(view.pid, {:pipeline_changed, task.id})

      assert has_element?(view, "[data-qa='question-card'] #question-prompt", "Which database?")
      refute has_element?(view, "#conversation-closed")
      refute render(view) =~ "Asked during"
      assert has_element?(view, "#question-option-0 [data-qa='recommended']", "Recommended")
      refute has_element?(view, "#question-option-1 [data-qa='recommended']")

      view |> element("#question-option-0") |> render_click()
      assert has_element?(view, "#answer-textarea", "Postgres")
      view |> element("#question-option-1") |> render_click()
      assert has_element?(view, "#answer-textarea", "SQLite")

      view |> form("#answer-question-form") |> render_submit()
      refute has_element?(view, "#send-answers-button")
      assert has_element?(view, "#question-tab-1[aria-selected='true']")

      view |> form("#answer-question-form", %{"answer" => "Yes"}) |> render_submit()
      view |> element("#send-answers-button") |> render_click()

      refute has_element?(view, "[data-qa='question-card']")
      assert has_element?(view, "#conversation-closed")
    end

    test "working in the question card does not read the diff, the worktree or CI again", %{
      conn: conn,
      task: task,
      engineer_run: run
    } do
      {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
      blocked = Repo.preload(blocked, task: :issue)

      Repo.insert!(%Question{
        task_id: blocked.task_id,
        run_id: blocked.id,
        prompt: "Which database?",
        options: ["Postgres", "MySQL"]
      })

      Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which region?"})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan&agent=engineer")
      reject(&Git.load_diff/3)
      reject(&Git.load_diff/4)
      reject(&Git.worktree_dirty?/1)
      reject(&Git.branch_unpushed?/1)
      reject(&Pipeline.get_ci_status/1)

      for typed <- [
            "U",
            "Us",
            "Use",
            "Use Postgres",
            "Use Postgres 16 with the default extensions, and keep the pool at ten connections"
          ] do
        view |> form("#answer-question-form", %{"answer" => typed}) |> render_change()
        assert has_element?(view, "#answer-textarea", typed)
      end

      view |> element("#question-option-1") |> render_click()
      assert has_element?(view, "#question-option-1.bg-blue-100")

      view |> element("#question-tab-1") |> render_click()
      assert has_element?(view, "#question-prompt", "Which region?")
    end

    test "a draft typed in one view stays out of another view of the same task", %{
      conn: conn,
      task: task,
      engineer_run: run,
      repo: repo
    } do
      {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
      blocked = Repo.preload(blocked, task: :issue)
      Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which database?"})

      assert {:ok, typing, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan&agent=engineer")
      assert {:ok, idle, _html} = live(conn, ~p"/tasks/#{task.id}")
      typing |> form("#answer-question-form", %{"answer" => "Half typed"}) |> render_change()

      File.write!(
        Path.join(repo, "branch.diff"),
        """
        diff --git a/fresh.ex b/fresh.ex
        new file (untracked)
        --- /dev/null
        +++ b/fresh.ex
        @@ -0,0 +1 @@
        +just written
        """,
        [:append]
      )

      _logged = Pipeline.append_run_events(run.id, nil, ["[tool write_file] fresh.ex"])
      _settled = render(idle)
      _settled = render(idle)

      assert has_element?(idle, "[data-qa='diff-file-row']", "fresh.ex")
      refute has_element?(idle, "#answer-textarea", "Half typed")
      assert has_element?(typing, "#answer-textarea", "Half typed")
    end

    # Reading and highlighting a large branch is the slow part, and the first page
    # is thrown away the moment the live view connects.
    test "a task at Engineer opens on the diff the engineer produced, which only the live view reads", %{
      conn: conn,
      task: task,
      repo: repo
    } do
      html = conn |> get(~p"/tasks/#{task.id}") |> html_response(200)

      assert html =~ "diff_loading"
      refute html =~ "diff_file_section"

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#review-item-diff[aria-current='true']")
      assert has_element?(view, "#review-pane[data-item='diff'] #diff-view")
      assert has_element?(view, "[data-qa='diff-file-row']", "shipped.ex")
      assert has_element?(view, "[data-qa='diff_file_section']", "shipped.ex")
      refute has_element?(view, "[data-qa='diff_loading']")

      # A file an agent writes is read off disk again once its save is heard.
      File.write!(
        Path.join(repo, "branch.diff"),
        """
        diff --git a/fresh.ex b/fresh.ex
        new file (untracked)
        --- /dev/null
        +++ b/fresh.ex
        @@ -0,0 +1 @@
        +new
        """,
        [:append]
      )

      send(view.pid, {:output_saved, task.id})
      eventually(fn -> assert has_element?(view, "[data-qa='diff-file-row']", "fresh.ex") end)
    end

    test "a passed Worktree setup block opened from its header renders its output in the box that scrolls to its end",
         %{conn: conn, task: task, engineer_run: run} do
      setup =
        %OsProcess{}
        |> OsProcess.changeset(%{
          run_id: run.id,
          task_id: task.id,
          kind: :setup,
          command: "./bin/setup",
          exit_code: 0,
          stream_path: "/tmp/#{run.id}-setup.log",
          status: :finished,
          started_at: DateTime.utc_now()
        })
        |> Repo.insert!()

      Pipeline.append_run_events(run.id, setup.id, ["deps fetched", "all set"])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan&agent=engineer")
      refute has_element?(view, "[data-qa=command-output]")

      view |> element("[data-qa=command-block] button", "./bin/setup") |> render_click()

      assert has_element?(view, "pre[data-qa=command-output][phx-hook=CommandOutput]", "all set")
    end

    test "the header links the task's pull request", %{conn: conn, task: task} do
      {:ok, task} =
        Pipeline.update_task(task, %{pr_number: 12, pr_url: "https://github.com/org/app/pull/12", pr_is_draft: true})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#task-pull-request[href='https://github.com/org/app/pull/12']", "PR #12")
      refute has_element?(view, "#task-pull-request", "Draft")
    end

    # Only Plan, and then the review agent, take messages, so the engineer's run is read as its record.
    test "the engineer's run is read beside the plan with no composer, and a message sent anyway is dropped", %{
      conn: conn,
      task: task,
      engineer_run: run
    } do
      {:ok, _moved} = Pipeline.update_task(task, %{stage: :review})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan&agent=engineer")

      refute has_element?(view, "#chat-composer-form")

      assert has_element?(
               view,
               "#conversation-closed",
               "Only Plan, and then the review agent, take messages. This is a record of what this agent did."
             )

      # A page drawn before the conversation closed can still send a message, and the closed conversation drops it.
      view |> with_target("#conversation-tab-root") |> render_click("send_chat", %{"message" => "One more thing"})
      refute Enum.any?(Pipeline.list_run_events(run), &(&1.line =~ "One more thing"))
    end

    test "says so when the engineer has changed nothing", %{conn: conn, task: task, repo: repo} do
      File.write!(Path.join(repo, "branch.diff"), "")

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#diff-empty-state", "Nothing has been changed on this branch yet.")
      refute has_element?(view, "[data-qa='diff-file-row']")
    end

    test "the filter switches between the branch and what is uncommitted", %{conn: conn, task: task, repo: repo} do
      wip = """
      diff --git a/wip.ex b/wip.ex
      new file (untracked)
      --- /dev/null
      +++ b/wip.ex
      @@ -0,0 +1 @@
      +uncommitted
      """

      File.write!(Path.join(repo, "branch.diff"), wip, [:append])
      File.write!(Path.join(repo, "uncommitted.diff"), wip)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "[data-qa='diff-file-row']", "shipped.ex")
      assert has_element?(view, "[data-qa='diff-file-row']", "wip.ex")

      view |> with_target("#diff-view") |> render_click("pick_commit", %{"commit" => "uncommitted"})

      refute has_element?(view, "[data-qa='diff-file-row']", "shipped.ex")
      assert has_element?(view, "[data-qa='diff-file-row']", "wip.ex")
    end

    # A view that happens to be empty is still a view: without the toolbar there
    # is no way back to the one that has the changes in it.
    test "an empty uncommitted view can still be switched out of", %{conn: conn, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> with_target("#diff-view") |> render_click("pick_commit", %{"commit" => "uncommitted"})

      assert has_element?(view, "[data-qa='diff_empty_state']", "Everything in the worktree is committed.")

      view |> element("#diff-commit-option-branch") |> render_click()
      assert has_element?(view, "[data-qa='diff-file-row']", "shipped.ex")
    end

    test "marking a file read collapses it, for this reader only, and selecting it in the tree opens it again", %{
      conn: conn,
      task: task,
      scope: scope
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("[data-qa='diff-viewed-checkbox']") |> render_click()

      assert %{"shipped.ex" => _digest} = Git.list_viewed_files(scope, task, :diff)
      assert Git.list_viewed_files(user_scope(), task, :diff) == %{}

      refute has_element?(view, "[data-qa='diff_line_row']")

      view |> element("[data-qa='diff_collapse_toggle']") |> render_click()
      assert has_element?(view, "[data-qa='diff_line_row']")

      view |> element("[data-qa='diff_collapse_toggle']") |> render_click()
      refute has_element?(view, "[data-qa='diff_line_row']")

      _clicked = view |> element("[data-qa='diff-file-row']") |> render_click()

      assert has_element?(view, "[data-qa='diff_line_row']")
      assert has_element?(view, "[data-qa='diff-file-row'][aria-current='true']", "shipped.ex")
      assert_push_event(view, "diff:scroll_to", %{path: "shipped.ex"})

      # The file a finding sent the reader to stays open however read it is.
      assert {:ok, sent, _html} = live(conn, ~p"/tasks/#{task.id}?file=shipped.ex")
      assert has_element?(sent, "[data-qa='diff_line_row']")
    end

    test "marking a file reviewed goes on to the next unreviewed file, without reading the diff again", %{
      conn: conn,
      task: task,
      repo: repo
    } do
      File.write!(
        Path.join(repo, "branch.diff"),
        """
        diff --git a/zeta.ex b/zeta.ex
        new file mode 100644
        --- /dev/null
        +++ b/zeta.ex
        @@ -0,0 +1 @@
        +also committed
        """,
        [:append]
      )

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      reject(&Git.load_diff/3)
      reject(&Git.load_diff/4)

      view |> element("#diff-header-shipped-ex [data-qa='diff-viewed-checkbox']") |> render_click()

      assert has_element?(view, "#diff-header-shipped-ex [data-qa='diff-viewed-checkbox'][aria-pressed='true']")
      refute has_element?(view, "#diff-file-shipped-ex [data-qa='diff_line_row']")
      assert has_element?(view, "[data-qa='diff_viewed_progress']", "1/2")
      assert_push_event(view, "diff:scroll_to", %{path: "zeta.ex"})
      assert has_element?(view, "[data-qa='diff-file-row'][aria-current='true']", "zeta.ex")
    end

    # The browser morphs every element under a component a patch names, so a click
    # that named the stage would redraw every line of a large branch.
    test "marking a file reviewed patches the parts it changed, not the pane around them", %{
      conn: conn,
      task: task,
      repo: repo
    } do
      File.write!(
        Path.join(repo, "branch.diff"),
        """
        diff --git a/zeta.ex b/zeta.ex
        new file mode 100644
        --- /dev/null
        +++ b/zeta.ex
        @@ -0,0 +1 @@
        +also committed
        """,
        [:append]
      )

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      [stage_cid] =
        view |> render() |> Floki.parse_fragment!() |> Floki.attribute("#task-detail", "data-phx-component")

      {_ref, _topic, proxy} = view.proxy
      1 = :erlang.trace(proxy, true, [:receive])

      view |> element("#diff-header-shipped-ex [data-qa='diff-viewed-checkbox']") |> render_click()
      _settled = render(view)
      :erlang.trace(proxy, false, [:receive])

      diffs =
        fn ->
          receive do
            {:trace, ^proxy, :receive, %Phoenix.Socket.Reply{payload: %{diff: diff}}} -> diff
            {:trace, ^proxy, :receive, %Message{event: "diff", payload: diff}} -> diff
            {:trace, ^proxy, :receive, _other} -> %{}
          after
            0 -> :done
          end
        end
        |> Stream.repeatedly()
        |> Enum.take_while(&(&1 != :done))

      assert Enum.any?(diffs, &Map.has_key?(&1, :c))

      for diff <- diffs do
        assert Map.keys(diff) -- [:c, :e] == []
        refute Map.has_key?(Map.get(diff, :c, %{}), String.to_integer(stage_cid))
      end

      assert has_element?(view, "#diff-header-shipped-ex [data-qa='diff-viewed-checkbox'][aria-pressed='true']")
      assert has_element?(view, "[data-qa='diff_viewed_progress']", "1/2")
      assert has_element?(view, "[data-qa='diff-file-row'][aria-current='true']", "zeta.ex")
    end

    # The pane is drawn whole from what it last drew whole, so being sent to a file
    # must not bring back the marks as they were then.
    test "a finding sending the reader to another file keeps the marks made since", %{
      conn: conn,
      task: task,
      repo: repo
    } do
      File.write!(
        Path.join(repo, "branch.diff"),
        """
        diff --git a/zeta.ex b/zeta.ex
        new file mode 100644
        --- /dev/null
        +++ b/zeta.ex
        @@ -0,0 +1 @@
        +also committed
        """,
        [:append]
      )

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#diff-header-shipped-ex [data-qa='diff-viewed-checkbox']") |> render_click()

      render_patch(view, ~p"/tasks/#{task.id}?file=zeta.ex")

      assert has_element?(view, "#diff-scroller[data-scroll-to='zeta.ex']")
      assert has_element?(view, "#diff-header-shipped-ex [data-qa='diff-viewed-checkbox'][aria-pressed='true']")
      assert has_element?(view, "[data-qa='diff_viewed_progress']", "1/2")
    end

    test "a refresh after one file is edited patches that file, not the pane around it", %{
      conn: conn,
      task: task,
      engineer_run: run,
      repo: repo
    } do
      wip = """
      diff --git a/wip.ex b/wip.ex
      new file (untracked)
      --- /dev/null
      +++ b/wip.ex
      @@ -0,0 +1 @@
      +first draft
      """

      File.write!(Path.join(repo, "branch.diff"), wip, [:append])
      File.write!(Path.join(repo, "uncommitted.diff"), wip)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      [stage_cid] =
        view |> render() |> Floki.parse_fragment!() |> Floki.attribute("#task-detail", "data-phx-component")

      {_ref, _topic, proxy} = view.proxy
      1 = :erlang.trace(proxy, true, [:receive])

      for patch <- ["branch.diff", "uncommitted.diff"] do
        path = Path.join(repo, patch)
        File.write!(path, path |> File.read!() |> String.replace("+first draft", "+second draft"))
      end

      send(view.pid, {:run_events, run.id, []})
      # The page forwards to the stage, and the stage to the file it changed, each
      # on a turn of its own, so each needs a sync before the file can be read.
      _settled = render(view)
      _settled = render(view)
      :erlang.trace(proxy, false, [:receive])

      diffs =
        fn ->
          receive do
            {:trace, ^proxy, :receive, %Message{event: "diff", payload: diff}} -> diff
            {:trace, ^proxy, :receive, _other} -> %{}
          after
            0 -> :done
          end
        end
        |> Stream.repeatedly()
        |> Enum.take_while(&(&1 != :done))

      assert Enum.any?(diffs, &Map.has_key?(&1, :c))

      for diff <- diffs do
        assert Map.keys(diff) -- [:c, :e] == []
        refute Map.has_key?(Map.get(diff, :c, %{}), String.to_integer(stage_cid))
      end

      assert has_element?(view, "[data-qa='diff_line_row']", "second draft")
      refute has_element?(view, "[data-qa='diff_line_row']", "first draft")
    end

    # The click came from a page drawn before the refresh, so it marked the old
    # version: the one on screen now has not been read.
    test "reviewing a version of a file the pane has moved past leaves it unread", %{
      conn: conn,
      task: task,
      engineer_run: run,
      repo: repo
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      [old_digest] =
        view
        |> render()
        |> Floki.parse_fragment!()
        |> Floki.attribute("[data-qa='diff-viewed-checkbox']", "phx-value-digest")

      branch = Path.join(repo, "branch.diff")
      File.write!(branch, branch |> File.read!() |> String.replace("+committed", "+rewritten"))
      send(view.pid, {:run_events, run.id, []})
      _settled = render(view)

      view
      |> element("[data-qa='diff-viewed-checkbox']")
      |> render_click(%{"path" => "shipped.ex", "digest" => old_digest})

      assert has_element?(view, "[data-qa='diff-viewed-checkbox'][aria-pressed='false']")
      assert has_element?(view, "[data-qa='diff_viewed_progress']", "0/1")
    end

    test "a file edited after it was reviewed comes back unread with its new lines", %{
      conn: conn,
      task: task,
      engineer_run: run,
      repo: repo
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("[data-qa='diff-viewed-checkbox']") |> render_click()
      assert has_element?(view, "[data-qa='diff-viewed-checkbox'][aria-pressed='true']")

      branch = Path.join(repo, "branch.diff")
      File.write!(branch, branch |> File.read!() |> String.replace("+committed", "+rewritten"))
      send(view.pid, {:run_events, run.id, []})
      # The page forwards to the stage, and the stage to the file it changed, each
      # on a turn of its own, so each needs a sync before the file can be read.
      _settled = render(view)
      _settled = render(view)

      assert has_element?(view, "[data-qa='diff-viewed-checkbox'][aria-pressed='false']")
      assert has_element?(view, "[data-qa='diff_viewed_progress']", "0/1")

      view |> element("[data-qa='diff_collapse_toggle']") |> render_click()
      assert has_element?(view, "[data-qa='diff_line_row']", "rewritten")
      refute has_element?(view, "[data-qa='diff_line_row']", "committed")
    end

    test "the toolbar puts the file list away and narrows it down", %{conn: conn, task: task, repo: repo} do
      wip = """
      diff --git a/wip.ex b/wip.ex
      new file (untracked)
      --- /dev/null
      +++ b/wip.ex
      @@ -0,0 +1 @@
      +uncommitted
      """

      File.write!(Path.join(repo, "branch.diff"), wip, [:append])
      File.write!(Path.join(repo, "uncommitted.diff"), wip)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#diff-file-filter") |> render_change(%{"query" => "wip"})

      refute has_element?(view, "[data-qa='diff-file-row']", "shipped.ex")
      assert has_element?(view, "[data-qa='diff-file-row']", "wip.ex")
      # The counts are of the whole diff, whatever the query leaves showing.
      assert has_element?(view, "[data-qa='diff_viewed_progress']", "0/2")

      view |> element("#diff-toggle-files") |> render_click()
      refute has_element?(view, "#diff-file-tree")
    end

    test "expanding a gap fills in the lines the diff left out", %{conn: conn, task: task, repo: repo} do
      File.write!(Path.join(repo, "uncommitted.diff"), """
      diff --git a/wide.ex b/wide.ex
      --- a/wide.ex
      +++ b/wide.ex
      @@ -1,4 +1,4 @@
      -line 1
      +changed 1
       line 2
       line 3
       line 4
      @@ -57,4 +57,4 @@
       line 57
       line 58
       line 59
      -line 60
      +changed 60
      """)

      # Read off disk, as the file is now.
      stub(Git, :expand_diff_gap, fn _task, "wide.ex", gap_index, start_line, end_line, :worktree ->
        {"wide.ex:#{gap_index}", for(n <- start_line..end_line, do: %{text: "line #{n}", html: nil})}
      end)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      # Against the branch wide.ex is one whole new file; the two edits to it only
      # read as two hunks with a gap between them once it is already committed.
      view |> with_target("#diff-view") |> render_click("pick_commit", %{"commit" => "uncommitted"})
      assert has_element?(view, "[data-qa='diff_gap_row']")

      view |> element("[data-qa='diff_gap_row']") |> render_click()

      refute has_element?(view, "[data-qa='diff_gap_row']")
      assert has_element?(view, "[data-qa='diff_line_row']", "line 30")
    end

    test "a cleaned-up worktree has no diff left to read", %{conn: conn, task: task} do
      {:ok, _gone} = Pipeline.update_task(task, %{worktree_path: "/tmp/gone_#{System.unique_integer([:positive])}"})
      stub(Git, :load_diff, fn _scope, _task, _filter, _previous -> {:error, :no_worktree} end)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#diff-empty-state")
      refute has_element?(view, "[data-qa='diff-file-row']")
    end

    test "keeps up with the worktree while the engineer works, at most every five seconds", %{
      conn: conn,
      task: task,
      engineer_run: run,
      repo: repo
    } do
      {:ok, _working} = Pipeline.update_run(run, %{status: :running})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      refute has_element?(view, "[data-qa='diff-file-row']", "midway.ex")

      File.write!(
        Path.join(repo, "branch.diff"),
        """
        diff --git a/midway.ex b/midway.ex
        new file (untracked)
        --- /dev/null
        +++ b/midway.ex
        @@ -0,0 +1 @@
        +midway
        """,
        [:append]
      )

      send(view.pid, {:run_events, run.id, []})
      _settled = render(view)

      assert has_element?(view, "[data-qa='diff-file-row']", "midway.ex")

      # A second batch inside the window does not go back to git.
      File.write!(
        Path.join(repo, "branch.diff"),
        """
        diff --git a/later.ex b/later.ex
        new file (untracked)
        --- /dev/null
        +++ b/later.ex
        @@ -0,0 +1 @@
        +later
        """,
        [:append]
      )

      send(view.pid, {:run_events, run.id, []})
      _settled = render(view)

      refute has_element?(view, "[data-qa='diff-file-row']", "later.ex")
    end

    # The engineer changes the worktree, so a finished turn changes no row.
    test "re-reads the diff when a turn finishes", %{conn: conn, task: task, engineer_run: run, repo: repo} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      refute has_element?(view, "[data-qa='diff-file-row']", "later.ex")

      File.write!(
        Path.join(repo, "branch.diff"),
        """
        diff --git a/later.ex b/later.ex
        new file (untracked)
        --- /dev/null
        +++ b/later.ex
        @@ -0,0 +1 @@
        +later
        """,
        [:append]
      )

      send(view.pid, {:os_process_finished, run, %{}})

      # The page forwards to the component, which renders on its own turn.
      _settled = render(view)
      assert has_element?(view, "[data-qa='diff-file-row']", "later.ex")
    end

    test "a comment saved on a line sits under it unsent, in either view, and tells the engineer nothing", %{
      conn: conn,
      task: task,
      engineer_run: run,
      repo: repo
    } do
      # tracked.txt was "one" on main, the branch committed "one\ntwo", and "two\nthree" is not committed yet.
      File.write!(
        Path.join(repo, "branch.diff"),
        """
        diff --git a/tracked.txt b/tracked.txt
        --- a/tracked.txt
        +++ b/tracked.txt
        @@ -1 +1,2 @@
        -one
        +two
        +three
        """,
        [:append]
      )

      File.write!(Path.join(repo, "uncommitted.diff"), """
      diff --git a/tracked.txt b/tracked.txt
      --- a/tracked.txt
      +++ b/tracked.txt
      @@ -1,2 +1,2 @@
      -one
       two
      +three
      """)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      stage = with_target(view, "#diff-view")

      render_click(stage, "open_diff_comment", %{
        "path" => "shipped.ex",
        "kind" => "added",
        "old_line" => "",
        "new_line" => "1"
      })

      view |> form("[data-qa='diff_comment_form']", %{"body" => "Say what was committed."}) |> render_submit()

      render_click(stage, "open_diff_comment", %{
        "path" => "tracked.txt",
        "kind" => "deleted",
        "old_line" => "1",
        "new_line" => ""
      })

      view |> form("[data-qa='diff_comment_form']", %{"body" => "Keep the first line."}) |> render_submit()

      assert has_element?(view, "#diff-file-shipped-ex [data-qa='diff_comment']", "Say what was committed.")
      assert has_element?(view, "#diff-file-tracked-txt [data-qa='diff_comment']", "Keep the first line.")
      assert has_element?(view, "#diff-file-tracked-txt [data-qa='diff_comment']", "Not sent")
      refute has_element?(view, "[data-qa='diff_comment_form']")

      view |> with_target("#diff-view") |> render_click("pick_commit", %{"commit" => "uncommitted"})

      render_click(stage, "open_diff_comment", %{
        "path" => "tracked.txt",
        "kind" => "context",
        "old_line" => "2",
        "new_line" => "1"
      })

      view |> form("[data-qa='diff_comment_form']", %{"body" => "Why keep this one?"}) |> render_submit()

      section = view |> element("#diff-file-tracked-txt") |> render() |> Floki.parse_fragment!() |> Floki.text()
      assert section =~ ~r/two.*Why keep this one\?.*three/s
      assert Pipeline.list_run_events(run) == []
    end

    test "unsent comments are still there after a reload, and only their author sees them", %{
      conn: conn,
      task: task
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view
      |> with_target("#diff-view")
      |> render_click("open_diff_comment", %{
        "path" => "shipped.ex",
        "kind" => "added",
        "old_line" => "",
        "new_line" => "1"
      })

      view |> form("[data-qa='diff_comment_form']", %{"body" => "Say what was committed."}) |> render_submit()

      assert {:ok, again, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(again, "#diff-file-shipped-ex [data-qa='diff_comment']", "Say what was committed.")
      assert has_element?(again, "[data-qa='diff-file-row'] [data-qa='diff_file_unsent']", "1")

      {:ok, someone} =
        Users.register_oauth_user(%{github_id: "gh_task_live_other", login: "someone", email: "someone@example.com"})

      {:ok, someone} = Users.update_user(system_scope(), someone, %{project_ids: [task.project_id]})

      assert {:ok, theirs, _html} = live(log_in_user(build_conn(), someone), ~p"/tasks/#{task.id}")
      refute has_element?(theirs, "[data-qa='diff_comment']")
      theirs |> element("#diff-list-comments", "Comments 0") |> render_click()
      assert has_element?(theirs, "#diff-comment-list", "Nobody has commented on this diff yet.")
    end

    test "everyone on the task sees sent and resolved comments as they happen, and only the author acts on them", %{
      task: task,
      scope: scope
    } do
      comment = %{path: "shipped.ex", line_kind: :added, line: 1, line_text: "committed", filter: :branch}
      {:ok, %{id: id}} = Pipeline.create_diff_comment(scope, task, Map.put(comment, :body, "Say what was committed."))

      {:ok, someone} =
        Users.register_oauth_user(%{github_id: "gh_task_live_other", login: "someone", email: "someone@example.com"})

      {:ok, someone} = Users.update_user(system_scope(), someone, %{project_ids: [task.project_id]})

      assert {:ok, theirs, _html} = live(log_in_user(build_conn(), someone), ~p"/tasks/#{task.id}")
      refute has_element?(theirs, "#diff-comment-#{id}")

      # Sent from the Review tray, which marks them sent and tells every page on the task.
      Repo.update_all(from(c in DiffComment, where: c.task_id == ^task.id), set: [status: :sent])
      Phoenix.PubSub.broadcast(Rail.PubSub, "diff_comments:#{task.id}", {:diff_comments_changed, task.id})
      {:ok, _unsent} = Pipeline.create_diff_comment(scope, task, Map.put(comment, :body, "Still a draft."))

      # The page hears of it and forwards to the stage, each on a turn of its own.
      _settled = render(theirs)
      _settled = render(theirs)
      author = scope.user.name || scope.user.login
      assert has_element?(theirs, "#diff-comment-#{id}", author)
      assert has_element?(theirs, "#diff-comment-#{id}", "Sent")
      refute has_element?(theirs, "#diff-comment-#{id}", "You")
      refute has_element?(theirs, "#diff-comment-#{id} [data-qa='diff_comment_resolve']")
      refute has_element?(theirs, "[data-qa='diff_comment']", "Still a draft.")

      theirs |> element("#diff-list-comments", "Comments 1") |> render_click()
      assert has_element?(theirs, "[data-qa='diff_comment_list_author']", author)
      refute has_element?(theirs, "[data-qa='diff_comment_list_resolve']")

      # A resolve forged from the teammate's page changes nothing.
      theirs
      |> with_target("#diff-view")
      |> render_click("resolve_diff_comment", %{"id" => id, "resolved" => "true"})

      assert [%{status: :sent}, %{status: :unsent}] = Pipeline.list_diff_comments(scope, task)

      [sent, _draft] = Pipeline.list_diff_comments(scope, task)
      {:ok, _resolved} = Pipeline.set_diff_comment_resolved(scope, sent, true)
      _settled = render(theirs)
      _settled = render(theirs)
      assert has_element?(theirs, "#diff-comment-#{id}[aria-expanded='false']", "Resolved")

      theirs |> element("#diff-comment-#{id}") |> render_click()
      assert has_element?(theirs, "#diff-comment-#{id}", "Say what was committed.")
      refute has_element?(theirs, "#diff-comment-#{id} [data-qa='diff_comment_unresolve']")

      assert {:ok, again, _html} = live(log_in_user(build_conn(), someone), ~p"/tasks/#{task.id}")
      assert has_element?(again, "#diff-comment-#{id}[aria-expanded='false']", "Resolved")
    end

    test "a comment whose line the engineer rewrote is lifted, quoting the line as it was", %{
      conn: conn,
      task: task,
      scope: scope,
      engineer_run: run,
      repo: repo
    } do
      {:ok, _saved} =
        Pipeline.create_diff_comment(scope, task, %{
          path: "shipped.ex",
          line_kind: :added,
          line: 1,
          line_text: "committed",
          filter: :branch,
          body: "Say what was committed."
        })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      branch = Path.join(repo, "branch.diff")
      File.write!(branch, branch |> File.read!() |> String.replace("+committed", "+rewritten"))
      send(view.pid, {:run_events, run.id, []})
      _settled = render(view)
      _settled = render(view)

      assert has_element?(
               view,
               "#diff-file-shipped-ex [data-qa='diff_comments_lifted']",
               "1 comment is on a line that has changed."
             )

      assert has_element?(view, "#diff-file-shipped-ex [data-qa='diff_comment_changed']", "Line changed")
      assert has_element?(view, "#diff-file-shipped-ex [data-qa='diff_comment_quote']", "committed")
    end

    test "an unsent comment cannot be resolved but can be edited, and a removed one is gone, a remove from a page drawn before it changing nothing",
         %{conn: conn, task: task, scope: scope} do
      comment = %{path: "shipped.ex", line_kind: :added, line: 1, line_text: "committed", filter: :branch}
      {:ok, kept} = Pipeline.create_diff_comment(scope, task, Map.put(comment, :body, "Keep this one."))
      {:ok, dropped} = Pipeline.create_diff_comment(scope, task, Map.put(comment, :body, "Drop this one."))

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#diff-comment-#{kept.id} [data-qa='diff_comment_remove']")
      refute has_element?(view, "#diff-comment-#{kept.id} [data-qa='diff_comment_resolve']")
      view |> with_target("#diff-view") |> render_click("resolve_diff_comment", %{"id" => kept.id, "resolved" => "true"})

      view
      |> with_target("#diff-view")
      |> render_click("resolve_diff_comment", %{"id" => "dcm_gone", "resolved" => "true"})

      assert has_element?(view, "#diff-comment-#{kept.id}", "Not sent")

      view |> element("[data-qa='diff_comment_remove'][phx-value-id='#{dropped.id}']") |> render_click()
      refute has_element?(view, "[data-qa='diff_comment']", "Drop this one.")
      assert has_element?(view, "[data-qa='diff_comment']", "Keep this one.")

      view |> element("#diff-comment-#{kept.id} [data-qa='comment_edit']") |> render_click()
      view |> form("#diff-comment-#{kept.id} [data-qa='comment_edit_form']", %{"body" => "Keep it."}) |> render_submit()
      # The box hears how its save went once the page has saved it.
      _settled = render(view)
      assert has_element?(view, "#diff-comment-#{kept.id}", "Keep it.")

      assert [%DiffComment{body: "Keep it."}] =
               scope |> Pipeline.list_diff_comments(task) |> Enum.filter(&(&1.id == kept.id))

      # A click from a page drawn before the removal names a comment that is gone.
      view |> with_target("#diff-view") |> render_click("remove_diff_comment", %{"id" => dropped.id})

      view |> element("[data-qa='diff_comment_remove'][phx-value-id='#{kept.id}']") |> render_click()
      refute has_element?(view, "[data-qa='diff_comment']")
      assert Pipeline.list_diff_comments(scope, task) == []
    end

    test "every line of the diff offers a comment, which can be put away and is not saved blank", %{
      conn: conn,
      task: task
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#diff-file-shipped-ex[data-comment-target] [data-qa='diff_comment_add']")

      stage = with_target(view, "#diff-view")
      open = %{"path" => "shipped.ex", "kind" => "added", "old_line" => "", "new_line" => "1"}

      render_click(stage, "open_diff_comment", open)
      view |> element("[data-qa='diff_comment_body']") |> render_keydown(%{"key" => "Escape"})
      refute has_element?(view, "[data-qa='diff_comment_form']")

      render_click(stage, "open_diff_comment", open)
      view |> form("[data-qa='diff_comment_form']", %{"body" => "Half a thought"}) |> render_change()
      assert has_element?(view, "[data-qa='diff_comment_body']", "Half a thought")

      view |> form("[data-qa='diff_comment_form']", %{"body" => "   "}) |> render_submit()
      assert has_element?(view, "[data-qa='diff_comment_form']")
      refute has_element?(view, "[data-qa='diff_comment']")

      view |> element("[data-qa='diff_comment_cancel']") |> render_click()
      refute has_element?(view, "[data-qa='diff_comment_form']")

      # A line that is not drawn, or a number that is not one, opens nothing.
      render_click(stage, "open_diff_comment", %{open | "new_line" => "40"})
      render_click(stage, "open_diff_comment", %{open | "new_line" => ""})
      refute has_element?(view, "[data-qa='diff_comment_form']")

      # A save from a page drawn before the composer closed has nothing to save.
      render_change(stage, "change_diff_comment", %{"body" => "Too late."})
      render_submit(stage, "save_diff_comment", %{"body" => "Too late."})
      refute has_element?(view, "[data-qa='diff_comment']")

      render_click(stage, "open_diff_comment", open)
      view |> with_target("#diff-view") |> render_click("pick_commit", %{"commit" => "uncommitted"})
      view |> element("#diff-commit-option-branch") |> render_click()
      refute has_element?(view, "[data-qa='diff_comment_form']")
    end

    # A box patched in place from one line to the next keeps the focus on the "+"
    # that moved it, and two files briefly holding one id is a clash in the page.
    test "the comment box opened on another line is a new one, named for its file and line", %{
      conn: conn,
      task: task,
      repo: repo
    } do
      File.write!(
        Path.join(repo, "branch.diff"),
        """
        diff --git a/tracked.txt b/tracked.txt
        --- a/tracked.txt
        +++ b/tracked.txt
        @@ -1 +1,2 @@
        -one
        +two
        +three
        """,
        [:append]
      )

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      stage = with_target(view, "#diff-view")

      render_click(stage, "open_diff_comment", %{
        "path" => "tracked.txt",
        "kind" => "added",
        "old_line" => "",
        "new_line" => "1"
      })

      assert has_element?(view, "#diff-comment-form-tracked-txt-added-1 #diff-comment-body-tracked-txt-added-1")

      render_click(stage, "open_diff_comment", %{
        "path" => "tracked.txt",
        "kind" => "added",
        "old_line" => "",
        "new_line" => "2"
      })

      assert has_element?(view, "#diff-comment-form-tracked-txt-added-2 #diff-comment-body-tracked-txt-added-2")
      refute has_element?(view, "#diff-comment-form-tracked-txt-added-1")

      render_click(stage, "open_diff_comment", %{
        "path" => "shipped.ex",
        "kind" => "added",
        "old_line" => "",
        "new_line" => "1"
      })

      assert has_element?(view, "#diff-comment-form-shipped-ex-added-1")
      assert [_one] = view |> render() |> Floki.parse_fragment!() |> Floki.find("[data-qa='diff_comment_form']")
    end

    # The Review tray sends what is in the database, so every tab the person has open has to show exactly that.
    test "a comment saved or removed in another tab shows here as it is", %{
      conn: conn,
      task: task,
      scope: scope
    } do
      assert {:ok, here, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, there, _html} = live(conn, ~p"/tasks/#{task.id}")
      open = %{"path" => "shipped.ex", "kind" => "added", "old_line" => "", "new_line" => "1"}

      for body <- ["Written in the other tab.", "Thought better of it."] do
        there |> with_target("#diff-view") |> render_click("open_diff_comment", open)
        there |> form("[data-qa='diff_comment_form']", %{"body" => body}) |> render_submit()
      end

      # The page hears of it and forwards to the stage, each on a turn of its own.
      _settled = render(here)
      _settled = render(here)
      assert has_element?(here, "[data-qa='diff_comment']", "Written in the other tab.")
      assert has_element?(here, "[data-qa='diff_comment']", "Thought better of it.")

      [_kept, dropped] = Pipeline.list_diff_comments(scope, task)
      there |> element("[data-qa='diff_comment_remove'][phx-value-id='#{dropped.id}']") |> render_click()

      _settled = render(here)
      _settled = render(here)
      refute has_element?(here, "[data-qa='diff_comment']", "Thought better of it.")
      assert has_element?(here, "[data-qa='diff_comment']", "Written in the other tab.")

      # This tab drew the comment before it was removed, so its Remove is stale.
      here |> with_target("#diff-view") |> render_click("remove_diff_comment", %{"id" => dropped.id})
      assert [%{status: :unsent}] = Pipeline.list_diff_comments(scope, task)
    end

    test "resolving a sent comment folds it in every tab, and unresolving sends nothing", %{
      conn: conn,
      task: task,
      scope: scope,
      engineer_run: run,
      repo: repo
    } do
      {:ok, %{id: id}} =
        Pipeline.create_diff_comment(scope, task, %{
          path: "shipped.ex",
          line_kind: :added,
          line: 1,
          line_text: "committed",
          filter: :branch,
          body: "Say what was committed."
        })

      # Sent from the Review tray, which marks them sent and tells every page on the task.
      Repo.update_all(from(c in DiffComment, where: c.task_id == ^task.id), set: [status: :sent])
      Phoenix.PubSub.broadcast(Rail.PubSub, "diff_comments:#{task.id}", {:diff_comments_changed, task.id})
      events = Pipeline.list_run_events(run)

      assert {:ok, here, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, there, _html} = live(conn, ~p"/tasks/#{task.id}")

      refute has_element?(here, "#diff-comment-#{id} [data-qa='diff_comment_remove']")
      here |> element("#diff-comment-#{id} [data-qa='diff_comment_resolve']") |> render_click()

      assert has_element?(here, "#diff-comment-#{id}[aria-expanded='false']", "Resolved")
      refute has_element?(here, "[data-qa='diff_comment_unresolve']")
      _settled = render(there)
      _settled = render(there)
      assert has_element?(there, "#diff-comment-#{id}[aria-expanded='false']", "Resolved")

      # A second click from a tab drawn before the first is a harmless repeat.
      there |> with_target("#diff-view") |> render_click("resolve_diff_comment", %{"id" => id, "resolved" => "true"})
      assert has_element?(there, "#diff-comment-#{id}[aria-expanded='false']")

      here |> element("#diff-comment-#{id}") |> render_click()
      assert has_element?(here, "#diff-comment-#{id}", "Say what was committed.")
      assert has_element?(here, "#diff-comment-#{id} [data-qa='diff_comment_unresolve']")
      refute has_element?(there, "#diff-comment-#{id} [data-qa='diff_comment_unresolve']")

      here |> element("#diff-comment-#{id} [data-qa='diff_comment_fold']") |> render_click()
      assert has_element?(here, "#diff-comment-#{id}[aria-expanded='false']")

      assert {:ok, again, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(again, "#diff-comment-#{id}[aria-expanded='false']", "Resolved")

      # Lifted once the engineer rewrites the line, it quotes the line when opened.
      branch = Path.join(repo, "branch.diff")
      File.write!(branch, branch |> File.read!() |> String.replace("+committed", "+rewritten"))
      assert {:ok, lifted, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(
               lifted,
               "#diff-file-shipped-ex [data-qa='diff_comments_lifted'] #diff-comment-#{id}",
               "Line changed"
             )

      lifted |> element("#diff-comment-#{id}") |> render_click()
      assert has_element?(lifted, "#diff-comment-#{id} [data-qa='diff_comment_quote']", "committed")

      lifted |> element("#diff-comment-#{id} [data-qa='diff_comment_unresolve']") |> render_click()
      assert has_element?(lifted, "#diff-comment-#{id}", "Sent")
      assert has_element?(lifted, "#diff-comment-#{id} [data-qa='diff_comment_resolve']")
      _settled = render(here)
      _settled = render(here)
      assert has_element?(here, "#diff-comment-#{id} [data-qa='diff_comment_resolve']")
      assert Pipeline.list_run_events(run) == events
    end

    test "a sent comment whose line the engineer rewrote is lifted, and stays so after a reload", %{
      conn: conn,
      task: task,
      scope: scope,
      engineer_run: run,
      repo: repo
    } do
      {:ok, %{id: id}} =
        Pipeline.create_diff_comment(scope, task, %{
          path: "shipped.ex",
          line_kind: :added,
          line: 1,
          line_text: "committed",
          filter: :branch,
          body: "Say what was committed."
        })

      # Sent from the Review tray, which marks them sent and tells every page on the task.
      Repo.update_all(from(c in DiffComment, where: c.task_id == ^task.id), set: [status: :sent])
      Phoenix.PubSub.broadcast(Rail.PubSub, "diff_comments:#{task.id}", {:diff_comments_changed, task.id})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      branch = Path.join(repo, "branch.diff")
      File.write!(branch, branch |> File.read!() |> String.replace("+committed", "+rewritten"))
      send(view.pid, {:run_events, run.id, []})
      _settled = render(view)
      _settled = render(view)

      for page <- [view, elem(live(conn, ~p"/tasks/#{task.id}"), 1)] do
        assert has_element?(page, "#diff-file-shipped-ex [data-qa='diff_comments_lifted'] #diff-comment-#{id}", "Sent")
        assert has_element?(page, "#diff-comment-#{id} [data-qa='diff_comment_changed']", "Line changed")
        assert has_element?(page, "#diff-comment-#{id} [data-qa='diff_comment_quote']", "committed")
        refute has_element?(page, "[data-qa='diff_comments_lifted']", "on a line that has changed")
      end
    end

    test "the comments list beside the diff jumps to a comment, unfolding what hides it", %{
      conn: conn,
      task: task,
      scope: scope
    } do
      {:ok, %{id: id}} =
        Pipeline.create_diff_comment(scope, task, %{
          path: "shipped.ex",
          line_kind: :added,
          line: 1,
          line_text: "committed",
          filter: :branch,
          body: "Say what was committed."
        })

      # Sent from the Review tray, which marks them sent and tells every page on the task.
      Repo.update_all(from(c in DiffComment, where: c.task_id == ^task.id), set: [status: :sent])
      Phoenix.PubSub.broadcast(Rail.PubSub, "diff_comments:#{task.id}", {:diff_comments_changed, task.id})
      [sent] = Pipeline.list_diff_comments(scope, task)
      {:ok, _resolved} = Pipeline.set_diff_comment_resolved(scope, sent, true)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#diff-header-shipped-ex [data-qa='diff_collapse_toggle']") |> render_click()
      view |> form("#diff-file-filter", %{"query" => "nothing-like-this"}) |> render_change()
      refute has_element?(view, "#diff-comment-#{id}")

      view |> element("#diff-list-comments", "Comments 1") |> render_click()
      refute has_element?(view, "[data-qa='diff-file-row']")
      assert has_element?(view, "[data-qa='diff_comment_group_resolved']", "Resolved 1")

      view |> element("[data-qa='diff_comment_list_jump'][phx-value-id='#{id}']") |> render_click()

      assert_push_event(view, "diff:scroll_to", %{id: "diff-comment-" <> ^id})
      assert has_element?(view, "#diff-comment-#{id} [data-qa='diff_comment_unresolve']")
      assert has_element?(view, "[data-qa='diff_comment_list_row'][aria-current='true']", "Say what was committed.")

      view |> element("[data-qa='diff_comment_list_resolve'][phx-value-id='#{id}']") |> render_click()
      assert has_element?(view, "[data-qa='diff_comment_group_sent']", "Sent 1")
      assert has_element?(view, "#diff-comment-#{id} [data-qa='diff_comment_resolve']")

      # A row from a page drawn before the comment went is a jump to nowhere.
      view |> with_target("#diff-view") |> render_click("select_diff_comment", %{"id" => "dcm_gone"})

      view |> element("#diff-list-files") |> render_click()
      assert has_element?(view, "[data-qa='diff-file-row']", "shipped.ex")
    end
  end

  describe "the conversation, which the page hosts and feeds" do
    setup %{project: project, task: task, run: run} do
      {:ok, other_role} = Roles.get_role(project_id: project.id, stage: :engineer)

      {:ok, other_run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: other_role.id,
          status: :finished,
          conversation_id: "sess_engineer",
          started_at: ~U[2026-09-09 09:00:00Z]
        })

      {:ok, working} =
        Pipeline.update_run(run, %{
          status: :running,
          stage_outcome: :in_progress,
          conversation_id: "sess_product",
          started_at: ~U[2026-09-09 10:00:00Z]
        })

      Pipeline.append_run_events(working.id, nil, ["[tool read_file] lib/rail.ex"])

      # Git is only ever asked through Rail.Git, so the worktree is a directory, on a branch git cannot read.
      worktree = Path.join(task.scratch_path, "worktree")
      Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
      {:ok, task} = Pipeline.update_task(task, %{worktree_path: worktree})

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      %{task: task, run: working, other_role: other_role, other_run: other_run}
    end

    # One scroller serves every tab, so the scroll hook tells another run from a patch by its id.
    test "switches to another agent on request, and stays there while the stage does, its scrollers naming the run", %{
      conn: conn,
      task: task,
      run: run,
      other_run: other_run
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      assert has_element?(view, "#chat-messages[data-run-id='#{run.id}']")

      view |> element("#conversation-agent-engineer") |> render_click()
      assert_patch(view, ~p"/tasks/#{task.id}?item=plan&agent=engineer")
      assert has_element?(view, "#metadata-run-conversation-id", "sess_engineer")
      assert has_element?(view, "#chat-messages[data-run-id='#{other_run.id}']")

      send(view.pid, :task_changed)
      assert has_element?(view, "#metadata-run-conversation-id", "sess_engineer")

      view |> element("#toggle-raw-log") |> render_click()
      assert has_element?(view, "#raw-log-container[data-run-id='#{other_run.id}']")
    end

    # Plan takes the messages until its plan is approved, and then the review agent does.
    test "moving on to Review moves the conversation to the review agent's run", %{
      conn: conn,
      task: task,
      project: project
    } do
      {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      assert has_element?(view, "#metadata-run-conversation-id", "sess_product")

      {:ok, _reviewing} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: lead.id,
          status: :finished,
          conversation_id: "sess_review",
          started_at: DateTime.utc_now()
        })

      {:ok, _moved} = Pipeline.update_task(task, %{stage: :review})
      send(view.pid, :task_changed)

      assert has_element?(view, "#metadata-run-conversation-id", "sess_review")
      assert has_element?(view, "#chat-composer-form")
    end

    test "stopping with nothing queued leaves the composer as it was", %{conn: conn, task: task, run: run} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> element("#stop-run") |> render_click()

      assert has_element?(view, "#chat-input")
      refute has_element?(view, "#chat-input", "Please")
      assert %Run{status: :finished} = Repo.reload!(run)
    end

    test "each tool step carries an icon for its kind", %{conn: conn, task: task, run: run} do
      Pipeline.append_run_events(run.id, nil, [
        "[tool] Edit lib/rail.ex",
        "[tool] Bash mix test",
        "[tool] Grep defmodule",
        "[tool] WebFetch https://example.com",
        "[tool] Task explore",
        "[tool] TodoWrite plan",
        "[tool] Mystery thing",
        "[tool] Read",
        "[tool unterminated",
        "[tool error] It broke"
      ])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> element("[data-qa='activity-tile'] button") |> render_click()

      html = view |> element("[data-qa='activity-content']") |> render()

      for icon <- [
            "pi-file-text",
            "pi-pencil-simple",
            "pi-terminal-window",
            "pi-magnifying-glass",
            "pi-globe",
            "pi-robot",
            "pi-list-checks",
            "pi-wrench",
            "pi-warning-circle"
          ] do
        assert html =~ icon
      end

      assert has_element?(view, "[data-qa='activity-step']", "[tool unterminated")
      assert html =~ ">It broke</p>"
    end

    test "a line already loaded is not appended again when its broadcast arrives", %{
      conn: conn,
      task: task,
      run: run
    } do
      entries = Pipeline.append_run_events(run.id, nil, ["[human] it is connected now"])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      send(view.pid, {:run_events, run.id, entries})

      bubble = view |> element("[data-qa='human-bubble']") |> render()
      assert length(String.split(bubble, "it is connected now")) == 2
    end

    test "shows the raw log on request, colored by source, wrapped in the height its column leaves, and the chat again after",
         %{conn: conn, task: task, run: run} do
      Pipeline.append_run_events(run.id, nil, [
        "[error] bad",
        "[human] hi",
        "[rail] note",
        "plain words",
        ~s({"type":"assistant","message":{"content":[{"type":"text","text":"#{String.duplicate("x", 400)}"}]}})
      ])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> element("#toggle-raw-log") |> render_click()

      assert has_element?(view, "[data-qa='raw-log-line'].text-red-400", "[error] bad")
      assert has_element?(view, "[data-qa='raw-log-line'].text-cyan-300", "[tool read_file]")
      assert has_element?(view, "[data-qa='raw-log-line'].text-amber-300", "[human] hi")
      assert has_element?(view, "[data-qa='raw-log-line'].text-green-400", "[rail] note")
      assert has_element?(view, "[data-qa='raw-log-line'].text-zinc-300", "plain words")

      # It takes whatever height its column leaves, wraps long lines and never scrolls sideways.
      doc = view |> render() |> Floki.parse_fragment!()
      assert [class] = Floki.attribute(doc, "#raw-log-container", "class")
      assert "min-h-0" in String.split(class)
      refute "min-h-[400px]" in String.split(class)
      assert ["overflow-y-auto", "overflow-x-hidden"] -- String.split(class) == []

      assert [_first | _rest] = line_classes = Floki.attribute(doc, "[data-qa='raw-log-line']", "class")
      assert Enum.all?(line_classes, &("wrap-break-word" in String.split(&1)))

      assert "[tool read_file] lib/rail.ex" in (doc |> Floki.find("[data-qa='raw-log-line']") |> Enum.map(&Floki.text/1))

      view |> element("#toggle-raw-log") |> render_click()
      assert has_element?(view, "[data-qa='chat-pane']")
    end

    test "opens and closes the tool activity behind a turn", %{conn: conn, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      assert has_element?(view, "[data-qa='activity-tile']")
      refute has_element?(view, "[data-qa='activity-content']")

      view |> element("[data-qa='activity-tile'] button") |> render_click()
      assert has_element?(view, "[data-qa='activity-content']")
      assert has_element?(view, "[data-qa='activity-step']", "read_file")
      assert has_element?(view, "[data-qa='activity-step']", "lib/rail.ex")

      view |> element("[data-qa='activity-tile'] button") |> render_click()
      refute has_element?(view, "[data-qa='activity-content']")
    end

    test "a refused save opens as a red step under the tool's name, carrying the sentence", %{
      conn: conn,
      task: task,
      run: run
    } do
      sentence = ~s(Refused, nothing saved. line: must be a whole number, got "88-94".)
      _logged = Pipeline.append_run_events(run.id, nil, ["[tool error mcp__rail__save_finding] #{sentence}"])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      view |> element("[data-qa='activity-tile']:last-of-type button") |> render_click()

      assert has_element?(view, "[data-qa='activity-step'].border-l-red-500 .font-medium", "save_finding")
      assert has_element?(view, "[data-qa='activity-step'].border-l-red-500 p", "must be a whole number")
      refute has_element?(view, "[data-qa='activity-step']", "mcp__rail__")
    end

    test "a line added to a turn is read with what the turn had already said", %{conn: conn, task: task, run: run} do
      call = %{"type" => "tool_use", "id" => "toolu_1", "name" => "Read", "input" => %{"file_path" => "lib/gone.ex"}}
      refusal = %{"type" => "tool_result", "tool_use_id" => "toolu_1", "is_error" => true, "content" => "No such file."}

      _logged =
        Pipeline.append_run_events(run.id, nil, [
          Jason.encode!(%{"type" => "assistant", "message" => %{"content" => [call]}})
        ])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      _logged =
        Pipeline.append_run_events(run.id, nil, [
          Jason.encode!(%{"type" => "user", "message" => %{"content" => [refusal]}})
        ])

      view |> element("[data-qa='activity-tile']:last-of-type button") |> render_click()

      # The refusal names its call only by id, so it reads under the tool's name
      # only if the call read before it is still held.
      assert has_element?(view, "[data-qa='activity-step'].border-l-red-500 .font-medium", "Read")
      assert has_element?(view, "[data-qa='activity-step'].border-l-red-500 p", "No such file.")
    end

    test "a turn whose lines are no longer the ones read is read afresh", %{conn: conn, task: task, run: run} do
      [_kept, gone] = Pipeline.append_run_events(run.id, nil, ["Reading the schema.", "It needs a new column."])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      assert has_element?(view, "[data-qa='role-bubble']", "It needs a new column.")

      Repo.delete_all(from(event in RunEvent, where: event.id == ^gone.id))
      view |> element("#chat-composer-form") |> render_submit(%{"message" => "Please add a test"})

      assert has_element?(view, "[data-qa='role-bubble']", "Reading the schema.")
      refute has_element?(view, "[data-qa='role-bubble']", "It needs a new column.")
    end

    test "lines that arrive faster than the page reads them are read together", %{conn: conn, task: task, run: run} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      :ok = :sys.suspend(view.pid)
      _logged = Pipeline.append_run_events(run.id, nil, ["Reading the schema."])
      _logged = Pipeline.append_run_events(run.id, nil, ["It needs a new column."])
      :ok = :sys.resume(view.pid)

      # The page hands the lines on in an update it sends itself, which can land after the render asked here.
      eventually(fn ->
        assert view |> element("[data-qa='role-bubble']") |> render() =~
                 ~r/Reading the schema\..*It needs a new column\./s
      end)
    end

    test "a message typed while the agent works waits on its run, and an empty one is not a message", %{
      conn: conn,
      task: task,
      run: run
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> element("#chat-composer-form") |> render_submit(%{"message" => "   "})
      assert %Run{pending_chat: nil} = Repo.reload!(run)
      refute has_element?(view, "#queued-banner")

      view |> element("#chat-composer-form") |> render_change(%{"message" => "Please add a test"})
      view |> element("#chat-composer-form") |> render_submit(%{"message" => "Please add a test"})

      assert has_element?(view, "#queued-banner", "Please add a test")
      assert %Run{pending_chat: "Please add a test"} = Repo.reload!(run)
    end

    test "pictures sit in the box until sent, can be taken out, and show in the message once sent", %{
      conn: conn,
      task: task,
      run: run
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view
      |> file_input("#chat-composer-form", :images, [
        %{name: "header.png", content: "PNG_BYTES", type: "image/png"},
        %{name: "footer.png", content: "OTHER_BYTES", type: "image/png"}
      ])
      |> preflight_upload()

      view |> element("#chat-composer-form") |> render_change(%{"_target" => ["images"]})
      assert has_element?(view, "#chat-attachments [data-qa='image-chip'][title='header.png']")
      assert has_element?(view, "#chat-attachments [data-qa='image-chip'][title='footer.png']")

      view |> element("[data-qa='image-chip'][title='header.png'] [data-qa='image-chip-remove']") |> render_click()
      view |> element("[data-qa='image-chip'][title='footer.png'] [data-qa='image-chip-remove']") |> render_click()
      refute has_element?(view, "#chat-attachments")

      pictures =
        file_input(view, "#chat-composer-form", :images, [
          %{name: "header.png", content: "PNG_BYTES", type: "image/png"},
          %{name: "footer.png", content: "FOOTER_BYTES", type: "image/png"}
        ])

      render_upload(pictures, "header.png")
      render_upload(pictures, "footer.png")
      view |> element("#chat-composer-form") |> render_submit(%{"message" => ""})

      refute has_element?(view, "#chat-attachments")
      assert has_element?(view, "#queued-banner", "Queued: 2 pictures (sends when")
      %Run{pending_chat: pending} = Repo.reload!(run)

      # In the order they sat in the box, in the message and in the bubble alike.
      [header, footer] =
        for "[Attached image, open it with Read: " <> path <- String.split(pending, "\n"),
            do: String.trim_trailing(path, "]")

      assert File.read!(header) == "PNG_BYTES"
      assert File.read!(footer) == "FOOTER_BYTES"
      bubble = "[data-qa='human-bubble-images']"
      assert has_element?(view, "#{bubble} a:first-child[href='/tasks/#{task.id}/attachments/#{Path.basename(header)}']")
      assert has_element?(view, "#{bubble} a:last-child[href='/tasks/#{task.id}/attachments/#{Path.basename(footer)}']")
    end

    test "a file that is not a picture is taken back out of the box, saying why", %{conn: conn, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      form = "#chat-composer-form"

      view |> file_input(form, :images, [%{name: "notes.txt", content: "text", type: "text/plain"}]) |> preflight_upload()
      view |> element(form) |> render_change(%{"_target" => ["images"]})

      refute has_element?(view, "[data-qa='image-chip']")
      assert has_element?(view, "#chat-image-error", "notes.txt is not a PNG, JPEG, GIF or WebP picture.")

      view
      |> file_input(form, :images, [%{name: "huge.png", content: :binary.copy("P", 10_000_001), type: "image/png"}])
      |> preflight_upload()

      view |> element(form) |> render_change(%{"_target" => ["images"]})
      assert has_element?(view, "#chat-image-error", "huge.png is over 10 MB, so it was not added.")

      view |> file_input(form, :images, [%{name: "ok.png", content: "PNG", type: "image/png"}]) |> preflight_upload()
      view |> element(form) |> render_change(%{"_target" => ["images"]})

      refute has_element?(view, "#chat-image-error")
      assert has_element?(view, "[data-qa='image-chip'][title='ok.png']")
      view |> element("[data-qa='image-chip'][title='ok.png'] [data-qa='image-chip-remove']") |> render_click()

      eleven = for n <- 1..11, do: %{name: "shot#{n}.png", content: "PNG", type: "image/png"}
      view |> file_input(form, :images, eleven) |> preflight_upload()
      view |> element(form) |> render_change(%{"_target" => ["images"]})
      assert has_element?(view, "#chat-image-error", "Up to 10 pictures go at a time, so shot11.png was not added.")
      assert has_element?(view, "[data-qa='image-chip'][title='shot10.png']")
    end

    test "a queued message's pictures read as a count beside its words", %{conn: conn, task: task, run: run} do
      {:ok, _queued} =
        Pipeline.update_run(run, %{
          pending_chat: "Look\n[Attached image, open it with Read: /a.png]\n[Attached image, open it with Read: /b.png]"
        })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      assert has_element?(view, "#queued-banner", ~s(Queued: "Look" + 2 pictures))
    end

    test "stopping hands a queued message's pictures back as pictures, to remove or send again", %{
      conn: conn,
      task: task,
      run: run
    } do
      on_exit(fn -> File.rm_rf(task.scratch_path) end)
      images = [%{name: "a.png", data: "A"}, %{name: "b.png", data: "B"}]
      {:ok, :queued, queued} = Pipeline.send_message(system_scope(), run, "Look", images: images)
      {"Look", [kept, dropped]} = Pipeline.split_message_images(queued.pending_chat)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view
      |> file_input("#chat-composer-form", :images, [%{name: "notes.txt", content: "text", type: "text/plain"}])
      |> preflight_upload()

      view |> element("#chat-composer-form") |> render_change(%{"_target" => ["images"]})
      assert has_element?(view, "#chat-image-error")
      view |> element("#cancel-queued-message") |> render_click()

      refute has_element?(view, "#chat-image-error")
      assert has_element?(view, "#chat-input", "Look")
      refute render(view) =~ "Attached image, open it with Read"
      assert has_element?(view, "[id='chat-held-#{kept}'] img[src='/tasks/#{task.id}/attachments/#{kept}']")

      view |> element("[id='chat-held-#{dropped}'] [data-qa='image-chip-remove']") |> render_click()
      refute has_element?(view, "[id='chat-held-#{dropped}']")

      {:ok, _running} = Pipeline.update_run(Repo.reload!(run), %{status: :running})
      view |> element("#chat-composer-form") |> render_submit(%{"message" => ""})

      refute has_element?(view, "#chat-attachments")
      assert {"", [^kept]} = Pipeline.split_message_images(Repo.reload!(run).pending_chat)
    end

    test "stopping hands the undelivered message back to the composer", %{conn: conn, task: task, run: run} do
      {:ok, _queued} = Pipeline.update_run(run, %{pending_chat: "Please add a test"})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> element("#cancel-queued-message") |> render_click()

      assert has_element?(view, "#chat-input", "Please add a test")
      assert %Run{pending_chat: nil, status: :finished} = Repo.reload!(run)
    end

    test "stopping puts the undelivered message ahead of the draft", %{conn: conn, task: task, run: run} do
      {:ok, _queued} = Pipeline.update_run(run, %{pending_chat: "Please add a test"})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> element("#chat-composer-form") |> render_change(%{"message" => "Also this"})
      view |> element("#cancel-queued-message") |> render_click()

      assert render(view) =~ "Please add a test\n\nAlso this"
    end

    test "send now cuts the turn short and delivers what was queued", %{conn: conn, task: task, run: run} do
      {:ok, _queued} = Pipeline.update_run(run, %{pending_chat: "Please add a test"})

      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> element("#send-queued-now") |> render_click()

      assert has_element?(view, "#conversation-tab-root")
    end

    test "new log lines reach the conversation while it is open, and lines for another run, on the task or not, stay out",
         %{conn: conn, task: task, run: run, other_run: other_run} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      send(view.pid, {:run_events, other_run.id, [%{id: "evt_designer", line: "The designer's line"}]})
      send(view.pid, {:run_events, "run_somebody_else", [%{line: "Not for this page"}]})
      send(view.pid, {:run_events, run.id, [%{id: UXID.generate!(), line: "A fresh line of output"}]})

      # The page forwards to the component, which renders on its own turn.
      _settled = render(view)
      assert render(view) =~ "A fresh line of output"
      refute render(view) =~ "The designer&#39;s line"
      refute render(view) =~ "The designer's line"
      refute render(view) =~ "Not for this page"
    end

    # The turns are read once and again only when a turn nobody has seen shows
    # up, so a second batch of lines for a turn already on screen is not another
    # query.
    test "more lines for a turn already on screen are not another read", %{conn: conn, task: task, run: run} do
      os_process =
        %OsProcess{}
        |> OsProcess.changeset(%{
          run_id: run.id,
          task_id: task.id,
          stream_path: "/tmp/#{run.id}.ndjson",
          status: :finished,
          started_at: DateTime.utc_now()
        })
        |> Repo.insert!()

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      for line <- ["the first thing it said", "the second thing it said"] do
        Pipeline.append_run_events(run.id, os_process.id, [line])
        _settled = render(view)
      end

      assert render(view) =~ "the second thing it said"
    end

    test "a queued message going out shows the run working", %{conn: conn, task: task, run: run} do
      {:ok, queued} = Pipeline.update_run(run, %{status: :finished, pending_chat: "One more thing"})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      assert has_element?(view, "#queued-banner")

      {:ok, _running} = Pipeline.update_run(queued, %{status: :running, pending_chat: nil})
      send(view.pid, {:run_changed, run.id})

      refute has_element?(view, "#queued-banner")
      assert has_element?(view, "#thinking-banner")
    end

    test "an OS process finishing refreshes the page", %{conn: conn, task: task, run: run} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      {:ok, _failed} = Pipeline.update_run(run, %{status: :finished, error: "It fell over."})
      send(view.pid, {:os_process_finished, run, %{}})

      assert has_element?(view, "[data-qa='task_error_card']", "It fell over.")
    end

    test "a turn finishing refreshes the page with the issue open too", %{conn: conn, task: task, run: run} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#review-item-issue") |> render_click()

      {:ok, _failed} = Pipeline.update_run(run, %{status: :finished, error: "It fell over."})
      send(view.pid, {:os_process_finished, run, %{}})

      assert has_element?(view, "[data-qa='issue-page']")
      assert has_element?(view, "[data-qa='task_status_chip']", "Plan failed")
    end

    test "a turn finishing re-reads the ticket the agent may have changed", %{conn: conn, task: task, run: run} do
      {:ok, _first} = Pipeline.save_plan(task, %{title: "A ticket", description: "The first draft."})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "[data-qa='plan_ticket']", "The first draft.")

      {:ok, _revised} = Pipeline.save_plan(task, %{description: "The revised draft."})
      send(view.pid, {:os_process_finished, run, %{}})

      # The page forwards to the component, which renders on its own turn.
      _settled = render(view)
      assert has_element?(view, "[data-qa='plan_ticket']", "The revised draft.")
    end
  end

  describe "the review stage" do
    setup %{project: project, task: task} do
      {:ok, role} = Roles.get_role(project_id: project.id, stage: :review_lead)
      {:ok, engineer_role} = Roles.get_role(project_id: project.id, stage: :engineer)

      # Git is only ever asked through Rail.Git, so the worktree is a directory, and the branch one git cannot
      # read against main: on one commit, with no history to label and no change. A test that needs a change
      # writes it as the patch in branch.diff, which the diff is read from. A finding's code is read from the task's
      # repository, so the worktree is a checkout that syncs into one, its files uncommitted.
      worktree = Path.join(task.scratch_path, "worktree")
      File.mkdir_p!(worktree)
      git!(System.tmp_dir!(), ["init", "--quiet", "--bare", worktree <> ".git"])
      git!(worktree, ["init", "--quiet", "-b", task.worktree_name])
      identity = ["-c", "user.name=Rail Test", "-c", "user.email=test@rail.local", "-c", "commit.gpgsign=false"]
      git!(worktree, identity ++ ["commit", "--quiet", "--allow-empty", "-m", "base"])
      File.write!(Path.join(worktree, "branch.diff"), "")
      # The seeded project's clone is not a repository, so there is no origin to write into the checkout's config.
      stub(Git, :write_checkout_config, fn _project, _task -> :ok end)
      {:ok, task} = Pipeline.update_task(task, %{stage: :review, worktree_path: worktree})

      stub(Git, :branch_fingerprint, fn _worktree_path ->
        %{head_sha: String.duplicate("b", 40), dirty_digest: "clean"}
      end)

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      # Rows come back unhighlighted, which the pane draws as their text.
      read_diff = fn scope, task ->
        viewed = Git.list_viewed_files(scope, task, :diff)

        {:ok,
         for file <- task.worktree_path |> Path.join("branch.diff") |> File.read!() |> parse_diff() do
           rows = Enum.map(file.rows, &Map.put(&1, :html, nil))
           Map.merge(file, %{rows: rows, viewed?: viewed[file.path] == file.digest})
         end}
      end

      stub(Git, :load_diff, fn scope, task, _filter -> read_diff.(scope, task) end)
      stub(Git, :load_diff, fn scope, task, _filter, _previous -> read_diff.(scope, task) end)
      stub(Git, :worktree_dirty?, fn _worktree_path -> false end)

      {:ok, _engineer_run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: engineer_role.id,
          status: :finished,
          stage_outcome: :done,
          conversation_id: "sess_review_stage_engineer",
          started_at: DateTime.utc_now()
        })

      {:ok, review_run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: role.id,
          status: :finished,
          stage_outcome: :done,
          conversation_id: "sess_review_stage",
          started_at: DateTime.utc_now()
        })

      # A code finding as the lead raises one; a test changes only the fields it is about.
      code = %{
        key: "unhandled-nil",
        kind: :code,
        raised_by: :code_reviewer,
        title: "Nil is not handled",
        problem: "The clause assumes a map.",
        file: "lib/rail/example.ex",
        line: 12,
        fix: "Match the empty map first.",
        why: "A task with no worktree crashes the page.",
        rule: "Every clause handles a missing map.",
        severity: :blocker,
        recommendation: :fix,
        places: [%{file: "lib/rail/example.ex", line: 12, label: "handle/1"}],
        evidence: [%{name: "The clause", kind: :code, file: "lib/rail/example.ex", line: 12}]
      }

      %{task: task, role: role, engineer_role: engineer_role, review_run: review_run, code: code}
    end

    test "Findings counts the findings to rule and Plan the review agent's questions, and Findings none while it runs", %{
      conn: conn,
      task: task,
      review_run: run,
      code: code
    } do
      for key <- ["a-blocker", "a-nit"], do: {:ok, _saved} = Pipeline.save_finding(task, %{code | key: key})
      {:ok, _pass} = Pipeline.save_review(task)
      {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})

      Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Why?"})

      assert {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert [
               "review-item-issue",
               "review-item-plan",
               "review-item-comments",
               "review-item-findings",
               "review-item-diff",
               "review-item-screens",
               "review-item-demo",
               "review-item-browser"
             ] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#review-items [data-qa='review_item']")
               |> Floki.attribute("id")

      assert has_element?(view, "#review-item-findings[aria-current='true']")
      assert has_element?(view, "#review-item-findings [data-qa='review_item_badge']", "2")
      assert has_element?(view, "#review-item-plan [data-qa='review_item_badge']", "1")

      {:ok, _running} = Pipeline.update_run(blocked, %{status: :running})
      send(view.pid, :task_changed)

      refute has_element?(view, "#review-item-findings [data-qa='review_item_badge']")
      assert has_element?(view, "#review-item-plan [data-qa='review_item_badge']", "1")
    end

    # The server refuses rulings, Finish review and fix rounds past Review, so the page offers none of them.
    test "at Finalize and after the merge Findings offers no rulings, Finish review or fix round", %{
      conn: conn,
      task: task,
      review_run: run,
      code: code
    } do
      {:ok, _saved} = Pipeline.save_finding(task, code)
      {:ok, _pass} = Pipeline.save_review(task)
      {:ok, finalizing} = Pipeline.update_task(task, %{stage: :finalize, pr_number: 151})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#review-item-findings[aria-current='true']")
      assert has_element?(view, "#review-finding-list", "Nil is not handled")
      refute has_element?(view, "#decide-fix-unhandled-nil")
      refute has_element?(view, "#review-send-tray")
      refute has_element?(view, "#finish-review")

      # A comment resumes the lead at Finalize and after the merge, and its turn is no round to fix.
      {:ok, _resumed} = Pipeline.update_run(run, %{status: :running})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      refute has_element?(view, "#finish-review")

      {:ok, _merged} = Pipeline.update_task(finalizing, %{stage: :merged, merged_at: DateTime.utc_now()})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      refute has_element?(view, "#finish-review")
    end

    # The merge queues the cleanup, and a page left open on the task hears it run.
    test "a page open on a merged task drops its comment tray once the cleanup job runs", %{
      conn: conn,
      scope: scope,
      task: task
    } do
      {:ok, _pass} = Pipeline.save_review(task)
      {:ok, task} = Pipeline.update_task(task, %{stage: :merged, merged_at: DateTime.utc_now(), pr_number: 151})
      diff = %{path: "lib/a.ex", line_kind: :added, line: 3, line_text: "x = 1", filter: :branch, body: "Name it."}
      {:ok, _unsent} = Pipeline.create_diff_comment(scope, task, diff)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      _settled = render(view)
      refute has_element?(view, "#cleanup-task")
      refute has_element?(view, "#discard-task")
      assert has_element?(view, "#send-review-tray", "Send 1")

      assert :ok = perform_job(CleanupMergedTask, %{task_id: task.id})

      eventually(fn ->
        refute has_element?(view, "#cleanup-task")
        refute has_element?(view, "#review-send-tray")
        assert has_element?(view, "[data-qa='task_detail_title']", "Task Live Issue")
      end)
    end

    test "clicking Finish review moves the task to Finalize, offers Ready for review, and the conversation stays the review agent's",
         %{
           conn: conn,
           task: task,
           role: role
         } do
      {:ok, _task} = Pipeline.update_task(task, %{pr_number: 151, pr_is_draft: false})
      {:ok, _pass} = Pipeline.save_review(task)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      # The stage hands the page its tray in a message of its own, which queues behind the first render.
      _settled = render(view)

      view |> element("#finish-review") |> render_click()
      # The click tells the page the task changed in a message of its own, which queues behind the click's render.
      _settled = render(view)

      assert %Task{stage: :finalize} = Repo.reload!(task)
      assert has_element?(view, "#task-ready-for-review", "Ready for review")
      assert has_element?(view, "#review-item-findings[aria-current='true']")
      assert has_element?(view, "[data-qa='task_status_chip']", "Ready to finalize")

      view |> element("#review-item-plan") |> render_click()
      assert has_element?(view, "#plan-chat #conversation-role-#{role.id}")
      assert has_element?(view, "#plan-chat #chat-input")
    end

    # Merging is claimed and heard before GitHub answers, so a second page holds Merge too.
    test "a second page shows Merging then Merged without a reload, and the Review conversation still sends", %{
      conn: conn,
      scope: scope,
      task: task,
      review_run: %Run{id: run_id}
    } do
      {:ok, _lead} =
        Users.update_user(system_scope(), scope.user, %{
          tech_lead: true,
          github_token: "gho_lead",
          github_token_expires_at: ~U[2100-01-01 00:00:00.000000Z]
        })

      {:ok, _task} =
        Pipeline.update_task(task, %{
          stage: :finalize,
          pr_number: 151,
          pr_is_draft: false,
          marked_ready_at: DateTime.utc_now()
        })

      {:ok, _pass} = Pipeline.save_review(task)
      test_pid = self()

      Req.Test.stub(Client, fn conn ->
        case {conn.method, conn.request_path} do
          {"POST", "/app/installations/" <> _id} ->
            Req.Test.json(conn, %{"token" => "ghs_app"})

          {"PUT", "/repos/example/test-seed/pulls/151/merge"} ->
            send(test_pid, {:merging, self()})
            assert_receive :answer, 2_000
            Req.Test.json(conn, %{"merged" => true, "sha" => "3c9a1f0e2b"})
        end
      end)

      assert {:ok, one, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, two, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      assert has_element?(two, "#task-merge:not([disabled])", "Merge")

      one |> element("#task-merge") |> render_click()
      assert_receive {:merging, github}, 2_000

      eventually(fn ->
        assert has_element?(two, "#task-merge[disabled]", "Merging…")
        assert has_element?(two, "[data-qa='task_status_chip']", "Merging")
      end)

      send(github, :answer)

      eventually(fn ->
        assert has_element?(two, "#task-merged", "Merged by")
        assert has_element?(two, "[data-qa='task_status_chip']", "Merged")
        refute has_element?(two, "#task-merge")
      end)

      expect(Tools, :start_os_process, fn %Run{id: ^run_id} = spawned, _argv ->
        send(test_pid, :resumed)
        {:ok, %OsProcess{run: spawned}}
      end)

      two |> element("#chat-composer-form") |> render_submit(%{"message" => "Say No comments yet"})
      assert_receive :resumed, 2_000
    end

    test "a second page shows a new approval without a reload", %{conn: conn, scope: scope, task: task} do
      {:ok, lead} =
        Users.update_user(system_scope(), scope.user, %{
          tech_lead: true,
          github_token: "gho_lead",
          github_token_expires_at: ~U[2100-01-01 00:00:00.000000Z]
        })

      {:ok, _task} =
        Pipeline.update_task(task, %{
          stage: :finalize,
          pr_number: 151,
          pr_is_draft: false,
          marked_ready_at: DateTime.utc_now()
        })

      {:ok, _pass} = Pipeline.save_review(task)
      {:ok, reviews} = Agent.start_link(fn -> [] end)

      Req.Test.stub(Client, fn conn ->
        case {conn.method, conn.request_path} do
          {"POST", "/app/installations/" <> _id} ->
            Req.Test.json(conn, %{"token" => "ghs_app"})

          {"GET", "/repos/example/test-seed/pulls/151/reviews"} ->
            Req.Test.json(conn, Agent.get(reviews, & &1))

          {"POST", "/repos/example/test-seed/pulls/151/reviews"} ->
            review = %{"user" => %{"login" => lead.login}, "state" => "APPROVED"}
            Agent.update(reviews, &[Map.put(review, "submitted_at", "2026-10-11T14:40:00Z") | &1])
            Req.Test.json(conn, Map.put(review, "id", 80))
        end
      end)

      assert {:ok, one, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, two, _html} = live(conn, ~p"/tasks/#{task.id}")
      render_async(two)
      assert has_element?(two, "#task-approve")
      refute has_element?(two, "#task-approved")

      one |> element("#task-approve") |> render_click()

      eventually(fn ->
        assert has_element?(two, "#task-approved", "Approved by you")
        refute has_element?(two, "#task-approve")
      end)
    end

    test "the tray opening a finding or a screen puts its item in the URL, as the stage opens it", %{
      conn: conn,
      task: task,
      code: code
    } do
      {:ok, _saved} = Pipeline.save_finding(task, code)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=demo")
      assert has_element?(view, "#review-pane[data-item=demo]")

      send(view.pid, {:open_review_finding, "unhandled-nil"})
      assert_patch(view, ~p"/tasks/#{task.id}?item=findings")
      assert has_element?(view, "#review-pane[data-item=findings]")
      assert has_element?(view, "#finding-unhandled-nil[aria-current=true]")

      send(view.pid, {:open_review_screen, "toolbar"})
      assert_patch(view, ~p"/tasks/#{task.id}?item=screens")
      assert has_element?(view, "#review-pane[data-item=screens]")
    end

    test "two pages on one task each keep their own item, and a link naming Demo opens Demo", %{
      conn: conn,
      task: task
    } do
      assert {:ok, one, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, two, _html} = live(conn, ~p"/tasks/#{task.id}")

      one |> element("#review-item-demo") |> render_click()
      to = assert_patch(one, ~p"/tasks/#{task.id}?item=demo")

      _settled = render(two)
      refute_patched(two)
      assert has_element?(two, "#review-pane[data-item=findings]")

      assert {:ok, pasted, _html} = live(conn, to)
      assert has_element?(pasted, "#review-pane[data-item=demo]")
    end

    test "ruling the last finding to rule takes the count off the Findings item", %{
      conn: conn,
      task: task,
      code: code
    } do
      {:ok, _saved} = Pipeline.save_finding(task, code)
      {:ok, _pass} = Pipeline.save_review(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#review-item-findings [data-qa='review_item_badge']", "1")

      view |> element("#decide-skip-unhandled-nil") |> render_click()

      # The ruling's broadcast reaches the page after the click returns.
      _settled = render(view)
      refute has_element?(view, "#review-item-findings [data-qa='review_item_badge']")
    end

    test "the header says whether Review is running, failed, waiting on the findings or ready to finalize", %{
      conn: conn,
      task: task,
      review_run: run
    } do
      {:ok, running} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "[data-qa='task_status_chip']", "Review running")

      {:ok, failed} = Pipeline.update_run(running, %{status: :finished, error: "The lead gave up."})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "[data-qa='task_status_chip']", "Review failed")

      {:ok, done} = Pipeline.update_run(failed, %{stage_outcome: :done, error: nil})
      {:ok, _pass} = Pipeline.save_review(task)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "[data-qa='task_status_chip']", ~r/^\s*Review\s*$/)
      assert has_element?(view, "[data-qa='task_status_chip'] .pi-list-checks")

      {:ok, stopped} = Pipeline.update_run(done, %{stage_outcome: :in_progress})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "[data-qa='task_status_chip']", "Review stopped")
      refute has_element?(view, "[data-qa='task_status_chip'] .pi-list-checks")

      {:ok, _finished} = Pipeline.start_fix_round(system_scope(), stopped)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "[data-qa='task_status_chip']", "Ready to finalize")
      assert has_element?(view, "[data-qa='task_status_chip'] .pi-flag")
      refute has_element?(view, "[data-qa='task_status_chip'] .pi-list-checks")

      # A review finished before Finalize shipped leaves its task at Review, ready to merge on GitHub.
      {:ok, _legacy} = Pipeline.update_task(Repo.reload!(task), %{stage: :review})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "[data-qa='task_status_chip']", "Ready to merge")
      assert has_element?(view, "[data-qa='task_status_chip'] .pi-check-circle")
    end

    test "working in the question card does not read the findings again", %{conn: conn, task: task, review_run: run} do
      {:ok, blocked} = Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress})
      blocked = Repo.preload(blocked, task: :issue)

      Repo.insert!(%Question{
        task_id: blocked.task_id,
        run_id: blocked.id,
        prompt: "Fix it here?",
        options: ["Yes", "No"]
      })

      Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Who owns it?"})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      reject(&Pipeline.list_findings/1)

      for typed <- ["Y", "Ye", "Yes", "Yes, in this branch"] do
        view |> form("#answer-question-form", %{"answer" => typed}) |> render_change()
        assert has_element?(view, "#answer-textarea", typed)
      end

      view |> element("#question-option-1") |> render_click()
      assert has_element?(view, "#question-option-1.bg-blue-100")

      view |> element("#question-tab-1") |> render_click()
      assert has_element?(view, "#question-prompt", "Who owns it?")
    end

    test "the list puts the worst finding first, each with where it is, and opens it", %{
      conn: conn,
      task: task,
      code: code
    } do
      {:ok, _nit} = Pipeline.save_finding(task, %{code | key: "naming-nit", title: "Poor variable name", severity: :nit})
      {:ok, _blocker} = Pipeline.save_finding(task, code)

      {:ok, _screen} =
        Pipeline.save_finding(task, %{
          key: "send-twice",
          kind: :screen,
          raised_by: :explorer,
          title: "Send stays enabled",
          problem: "A second click sends the same comments twice.",
          screen: "Engineer tab, Diff toolbar",
          steps: ["Click Send", "Click it again"],
          fix: "Disable Send until the server answers.",
          why: "Two runs for one round.",
          rule: "A round is sent once.",
          severity: :major,
          recommendation: :fix,
          places: [%{screen: "Engineer tab, Diff toolbar", label: "Send button"}],
          evidence: [%{name: "deliveries", kind: :log, text: "2 deliveries for one round"}]
        })

      {:ok, _pass} = Pipeline.save_review(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert ["finding-unhandled-nil", "finding-send-twice", "finding-naming-nit"] =
               view |> render() |> Floki.parse_fragment!() |> Floki.attribute("[data-qa='review_finding']", "id")

      assert has_element?(view, "#finding-unhandled-nil", "lib/rail/example.ex:12")
      assert has_element?(view, "#finding-send-twice", "Engineer tab, Diff toolbar")
      assert has_element?(view, "#finding-unhandled-nil[aria-current='true']")
      assert has_element?(view, "[data-qa='review_finding_detail']", "Nil is not handled")
      assert has_element?(view, "[data-qa='finding_position']", "1 of 3")
    end

    test "the reader walks the findings with Previous and Next, without going back to the list", %{
      conn: conn,
      task: task,
      code: code
    } do
      {:ok, _blocker} = Pipeline.save_finding(task, code)
      {:ok, _nit} = Pipeline.save_finding(task, %{code | key: "naming-nit", title: "Poor variable name", severity: :nit})
      {:ok, _pass} = Pipeline.save_review(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#finding-previous[disabled]")

      view |> element("#finding-next") |> render_click()

      assert has_element?(view, "[data-qa='review_finding_detail']", "Poor variable name")
      assert has_element?(view, "[data-qa='finding_position']", "2 of 2")
      assert has_element?(view, "#finding-naming-nit[aria-current='true']")
      assert has_element?(view, "#finding-next[disabled]")

      view |> element("#finding-previous") |> render_click()

      assert has_element?(view, "[data-qa='review_finding_detail']", "Nil is not handled")
    end

    # A finding names a line, so the pane shows the one hunk and opens the commit it was raised in, at that file.
    test "a finding shows the change it points at and opens its commit in the Diff item at that file", %{
      conn: conn,
      task: task,
      code: code
    } do
      # The branch is one commit, HEAD, which the finding is raised on.
      stub(Git, :load_branch_history, fn _task, _rounds ->
        commit = %{
          sha: String.duplicate("b", 40),
          short_sha: "bbbbbbb",
          parent: String.duplicate("0", 40),
          subject: "the change under review",
          at: DateTime.utc_now(),
          label: "Implement",
          merge?: false,
          main?: false,
          merged: nil,
          conflicts: [],
          files: 1,
          additions: 1,
          deletions: 1
        }

        %{base: "main", head: "bbbbbbb", commits: [commit], files: 1, additions: 1, deletions: 1}
      end)

      File.mkdir_p!(Path.join(task.worktree_path, "lib/rail"))

      File.write!(
        Path.join(task.worktree_path, "lib/rail/example.ex"),
        Enum.map_join(1..20, "", fn
          12 -> "the line the finding points at\n"
          n -> "line #{n}\n"
        end)
      )

      File.write!(Path.join(task.worktree_path, "branch.diff"), """
      diff --git a/lib/rail/example.ex b/lib/rail/example.ex
      --- a/lib/rail/example.ex
      +++ b/lib/rail/example.ex
      @@ -9,7 +9,7 @@ line 8
       line 9
       line 10
       line 11
      -line 12
      +the line the finding points at
       line 13
       line 14
       line 15
      """)

      {:ok, _saved} = Pipeline.save_finding(task, code)
      {:ok, _pass} = Pipeline.save_review(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "[data-qa='finding_diff']", "lib/rail/example.ex")
      assert has_element?(view, "[data-qa='diff_line_row']", "the line the finding points at")
      assert has_element?(view, "#finding-open-in-diff", "Open bbbbbbb in Diff")

      view |> element("#finding-open-in-diff") |> render_click()

      assert has_element?(view, "#review-pane[data-item='diff']")
      assert has_element?(view, "#diff-commit-picker", "bbbbbbb")
      assert has_element?(view, "#diff-scroller[data-scroll-to='lib/rail/example.ex']")
      assert has_element?(view, "[data-qa='diff_file_section'][data-path='lib/rail/example.ex']")
    end

    # Only the lines the finding names and a few either side are shown, so the pane has
    # to say what it left out rather than let the reader take it for the whole change.
    test "a finding's code says what it left out", %{conn: conn, task: task, code: code} do
      after_change =
        Enum.map_join(1..80, "", fn
          n when n in 8..40 -> "rewritten line #{n}\n"
          70 -> "changed near the bottom\n"
          n -> "line #{n}\n"
        end)

      File.mkdir_p!(Path.join(task.worktree_path, "lib/rail"))
      File.write!(Path.join(task.worktree_path, "lib/rail/example.ex"), after_change)

      # The patch git writes for it: two hunks, each with three lines either side.
      File.write!(
        Path.join(task.worktree_path, "branch.diff"),
        "diff --git a/lib/rail/example.ex b/lib/rail/example.ex\n--- a/lib/rail/example.ex\n+++ b/lib/rail/example.ex\n" <>
          "@@ -5,39 +5,39 @@ line 4\n" <>
          Enum.map_join(5..7, "", &" line #{&1}\n") <>
          Enum.map_join(8..40, "", &"-line #{&1}\n") <>
          Enum.map_join(8..40, "", &"+rewritten line #{&1}\n") <>
          Enum.map_join(41..43, "", &" line #{&1}\n") <>
          "@@ -67,7 +67,7 @@ line 66\n" <>
          Enum.map_join(67..69, "", &" line #{&1}\n") <>
          "-line 70\n+changed near the bottom\n" <> Enum.map_join(71..73, "", &" line #{&1}\n")
      )

      {:ok, _saved} = Pipeline.save_finding(task, %{code | key: "long-hunk", title: "A long change", line: 20})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "[data-qa='finding_code_footer']", "more changed lines")
      assert has_element?(view, "[data-qa='finding_code_footer']", "and 1 other change in this file.")
    end

    # Severity is the first thing a reader takes off the list, so every grade has to be distinguishable.
    test "each severity reads as itself, on its row and in the pane", %{conn: conn, task: task, code: code} do
      for severity <- [:blocker, :major, :minor, :nit],
          do:
            {:ok, _saved} =
              Pipeline.save_finding(task, %{code | key: "a-#{severity}", title: "A #{severity}", severity: severity})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      for {severity, dot} <- [blocker: "bg-red-500", major: "bg-amber-500", minor: "bg-amber-400", nit: "bg-slate-400"] do
        view |> element("#finding-a-#{severity}") |> render_click()

        assert has_element?(view, "#finding-a-#{severity} > span.#{dot}")
        assert has_element?(view, "#review-finding-detail h2", "A #{severity}")
        assert has_element?(view, "#review-finding-detail span", Atom.to_string(severity))
      end
    end

    # Two people watching the same review both see each finding the moment the
    # lead saves it, and neither can rule on it until the round finishes.
    test "a finding saved mid-round shows in every open tab, with nothing to rule on yet", %{
      conn: conn,
      task: task,
      review_run: run,
      code: code
    } do
      {:ok, _running} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})

      assert {:ok, one, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, two, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(one, "#review-no-findings", "Findings appear here as the round saves them.")

      {:ok, _saved} = Pipeline.save_finding(task, code)

      for view <- [one, two] do
        _settled = render(view)
        assert has_element?(view, "#finding-unhandled-nil", "Nil is not handled")
        assert has_element?(view, "[data-qa='review_finding_tally']", "1 so far · rule once round 1 finishes")
        assert has_element?(view, "[data-qa='finding_state']", "Rule on it once the round finishes")
        refute has_element?(view, "[data-qa='review_finding_state']", "Needs your call")
        refute has_element?(view, "[data-qa='decide_fix']")
      end
    end

    test "a screen comment saved in another tab shows in this tab's tray and screen view without a reload", %{
      conn: conn,
      task: task,
      scope: scope
    } do
      {:ok, _pass} = Pipeline.save_review(task)
      File.mkdir_p!(Path.join([task.scratch_path, "qa", "screens", "toolbar"]))
      File.write!(Path.join([task.scratch_path, "qa", "screens", "toolbar", "1.jpg"]), "jpeg")
      {:ok, _shot} = Pipeline.save_screen(task, %{key: "toolbar", label: "Toolbar", file: "screens/toolbar/1.jpg"})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-screens") |> render_click()
      view |> element("#screen-toolbar") |> render_click()

      {:ok, _comment} =
        Pipeline.create_screen_comment(scope, task, %{"key" => "toolbar", "body" => "From the other tab."})

      _settled = render(view)

      view |> element("#review-send-tray-fold") |> render_click()
      assert has_element?(view, "#review-send-tray [data-kind=screen]", "From the other tab.")
      assert has_element?(view, "#screen-view [data-qa=screen_comment]", "From the other tab.")
    end

    test "Finish review in one tab leaves another reader's comments in their tray", %{
      conn: conn,
      task: task,
      project: project
    } do
      {:ok, _pass} = Pipeline.save_review(task)

      {:ok, other} =
        Users.register_oauth_user(%{github_id: "gh_task_other", login: "task_other", email: "task_other@example.com"})

      {:ok, other} = Users.update_user(system_scope(), other, %{project_ids: [project.id]})

      {:ok, _theirs} =
        Pipeline.create_diff_comment(user_scope(user: other), task, %{
          path: "lib/a.ex",
          line_kind: :added,
          line: 1,
          line_text: "x",
          filter: :branch,
          body: "Theirs."
        })

      assert {:ok, other_view, _html} = live(log_in_user(build_conn(), other), ~p"/tasks/#{task.id}")
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#finish-review") |> render_click()
      _settled = render(other_view)
      _settled = render(other_view)

      # The task is at Finalize now, and the other reader's tray still holds their comment.
      other_view |> element("#review-send-tray-fold") |> render_click()
      assert has_element?(other_view, "#review-send-tray [data-kind=diff]", "Theirs.")
      assert has_element?(other_view, "#review-send-tray-hint", "The review is finished. Send reopens it")
    end

    test "a finished round that found nothing says so", %{conn: conn, task: task} do
      {:ok, _pass} = Pipeline.save_review(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#review-no-findings", "No findings.")
      assert has_element?(view, "#finish-review:not([disabled])")
    end

    # A run that stopped without closing its round and one that found nothing look the
    # same on the list, and only one of them is a review anybody should finish.
    test "a run that stopped without closing its round offers no Finish review", %{
      conn: conn,
      task: task,
      review_run: run
    } do
      {:ok, _stopped} = Pipeline.update_run(run, %{status: :finished, stage_outcome: :in_progress})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#review-no-findings", "No findings.")
      assert has_element?(view, "#finish-review[disabled]")
      assert has_element?(view, "#review-send-tray-hint", "Send waits for the first round to finish.")
    end

    # A finding is inserted rather than saved, so no broadcast reaches the page and only the turn finishing can.
    test "a turn finishing re-reads the findings it just recorded", %{
      conn: conn,
      task: task,
      review_run: run,
      code: code
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#review-no-findings")

      Repo.insert!(Finding.raise_changeset(%Finding{task_id: task.id, round: 1}, code))
      send(view.pid, {:os_process_finished, run, %{}})

      _settled = render(view)
      assert has_element?(view, "[data-qa='review_finding_detail']", "Nil is not handled")
    end

    test "a run started underneath the page holds the ruling", %{
      conn: conn,
      task: task,
      review_run: run,
      code: code
    } do
      {:ok, _saved} = Pipeline.save_finding(task, code)
      {:ok, _pass} = Pipeline.save_review(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      # Written past `update_run/2`, whose broadcast would take the ruling away before the page can be raced.
      run |> Run.changeset(%{status: :running}) |> Repo.update!()
      view |> element("#decide-skip-unhandled-nil") |> render_click()

      assert has_element?(view, "#review-error", "Something is still running on this task.")
      assert [%Finding{decision: nil}] = Pipeline.list_findings(task)
    end

    test "a task moved on underneath the page says where it went", %{conn: conn, task: task, code: code} do
      {:ok, _saved} = Pipeline.save_finding(task, code)
      {:ok, _pass} = Pipeline.save_review(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      {:ok, _moved} = Pipeline.update_task(task, %{stage: :merged})
      view |> element("#decide-fix-unhandled-nil") |> render_click()

      assert has_element?(view, "#review-error", "This task is at Merged, not Review.")
    end

    # An unruled finding goes on the review agent's recommendation, so one raised after the page loaded goes too.
    test "a finding raised underneath the page goes with the tray's Send", %{conn: conn, task: task, code: code} do
      {:ok, finding} = Pipeline.save_finding(task, code)
      {:ok, _pass} = Pipeline.save_review(task)
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), finding, :fix)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      refute has_element?(view, "#send-review-tray[disabled]")

      Repo.insert!(Finding.raise_changeset(%Finding{task_id: task.id, round: 1}, %{code | key: "raised-late"}))

      expect(Tools, :start_os_process, fn spawned, ["-p", prompt | _rest] ->
        assert prompt =~ "Sent 2 findings."
        assert prompt =~ "raised-late"
        {:ok, %OsProcess{run: spawned}}
      end)

      view |> element("#send-review-tray") |> render_click()
    end

    test "ruling on a finding keeps the list in place and reads the next one needing a call", %{
      conn: conn,
      task: task,
      code: code
    } do
      for {key, severity} <- [{"a-blocker", :blocker}, {"a-major", :major}, {"a-nit", :nit}],
          do: {:ok, _saved} = Pipeline.save_finding(task, %{code | key: key, title: key, severity: severity})

      {:ok, _pass} = Pipeline.save_review(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#decide-skip-a-blocker") |> render_click()

      assert ["finding-a-blocker", "finding-a-major", "finding-a-nit"] =
               view |> render() |> Floki.parse_fragment!() |> Floki.attribute("[data-qa='review_finding']", "id")

      assert has_element?(
               view,
               "#finding-a-blocker[data-state='dismissed'] [data-qa='review_finding_state']",
               "Don't fix"
             )

      assert has_element?(view, "#finding-a-major[aria-current='true']")
      assert has_element?(view, "[data-qa='review_finding_detail']", "a-major")
      assert has_element?(view, "[data-qa='finding_position']", "2 of 3")
    end

    test "with nothing needing a call below, the next one is above", %{conn: conn, task: task, code: code} do
      for {key, severity} <- [{"a-blocker", :blocker}, {"a-nit", :nit}],
          do: {:ok, _saved} = Pipeline.save_finding(task, %{code | key: key, title: key, severity: severity})

      {:ok, _pass} = Pipeline.save_review(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#finding-a-nit") |> render_click()
      view |> element("#decide-fix-a-nit") |> render_click()

      assert has_element?(view, "#finding-a-blocker[aria-current='true']")
    end

    test "the last ruling stays where it is and lets the fix round start", %{conn: conn, task: task, code: code} do
      [blocker, _nit] =
        for {key, severity} <- [{"a-blocker", :blocker}, {"a-nit", :nit}] do
          {:ok, saved} = Pipeline.save_finding(task, %{code | key: key, title: key, severity: severity})
          saved
        end

      {:ok, _pass} = Pipeline.save_review(task)
      {:ok, _decided} = Pipeline.decide_finding(system_scope(), blocker, :fix)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#finding-a-nit") |> render_click()
      view |> element("#decide-skip-a-nit") |> render_click()

      assert has_element?(view, "#finding-a-nit[aria-current='true']")
      refute has_element?(view, "[data-qa='review_finding_state']", "Needs your call")
      # The stage hands the tray its gate through the page, which queues behind a render already asked for.
      _settled = render(view)
      assert has_element?(view, "#send-review-tray:not([disabled])", "Send 1")
    end

    test "changing a ruling leaves the reader where they are", %{conn: conn, task: task, code: code} do
      [blocker, _major, _nit] =
        for {key, severity} <- [{"a-blocker", :blocker}, {"a-major", :major}, {"a-nit", :nit}] do
          {:ok, saved} = Pipeline.save_finding(task, %{code | key: key, title: key, severity: severity})
          saved
        end

      {:ok, _pass} = Pipeline.save_review(task)
      {:ok, _decided} = Pipeline.decide_finding(system_scope(), blocker, :fix)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#decide-skip-a-blocker") |> render_click()

      assert ["finding-a-blocker", "finding-a-major", "finding-a-nit"] =
               view |> render() |> Floki.parse_fragment!() |> Floki.attribute("[data-qa='review_finding']", "id")

      assert has_element?(view, "#finding-a-blocker[aria-current='true'][data-state='dismissed']")
    end

    # A double click's second click lands on the finding just moved to, which nobody has read.
    test "a double click rules only the finding that was read, and the one moved to is ruled once it has been seen", %{
      conn: conn,
      task: task,
      code: code
    } do
      # The page reads time off a clock the test holds still, however slow the machine is.
      stub(@clock, :monotonic_ms, fn -> 0 end)

      for {key, severity} <- [{"a-blocker", :blocker}, {"a-major", :major}, {"a-nit", :nit}],
          do: {:ok, _saved} = Pipeline.save_finding(task, %{code | key: key, title: key, severity: severity})

      {:ok, _pass} = Pipeline.save_review(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#decide-fix-a-blocker") |> render_click()
      view |> element("#decide-fix-a-major") |> render_click()

      assert [%{key: "a-blocker", decision: :fix}, %{key: "a-major", decision: nil}, %{key: "a-nit", decision: nil}] =
               Pipeline.list_findings(task)

      assert has_element?(
               view,
               "#finding-a-major[aria-current='true'] [data-qa='review_finding_state']",
               "Needs your call"
             )

      # The clock has moved past the double-click window.
      stub(@clock, :monotonic_ms, fn -> 1_000 end)
      view |> element("#decide-fix-a-major") |> render_click()

      assert [%{key: "a-blocker", decision: :fix}, %{key: "a-major", decision: :fix}, %{key: "a-nit", decision: nil}] =
               Pipeline.list_findings(task)
    end

    test "the row being read keeps itself in view", %{conn: conn, task: task, code: code} do
      for key <- ["a-blocker", "a-nit"], do: {:ok, _saved} = Pipeline.save_finding(task, %{code | key: key})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert ["CurrentInView", "CurrentInView"] =
               view |> render() |> Floki.parse_fragment!() |> Floki.attribute("[data-qa='review_finding']", "phx-hook")
    end

    # Leaving a suppressed finding alone is what its calibration rule already did, so Fix is the only call.
    test "a finding a calibration rule suppressed offers Fix only, and names the rule, linked for a role that opens Learnings",
         %{
           conn: conn,
           scope: %{user: user},
           project: project,
           task: task,
           code: code
         } do
      rule = learning(project, %{rule: "Don't flag a missing nil clause", kind: :calibration})
      {:ok, _saved} = Pipeline.save_finding(task, Map.put(code, :checklist_rule, rule.id))
      {:ok, _pass} = Pipeline.save_review(task)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(
               view,
               "#finding-unhandled-nil[data-state='suppressed'] [data-qa='review_finding_state']",
               "Suppressed"
             )

      assert has_element?(view, "#finding-suppressor", "Don't flag a missing nil clause")
      assert has_element?(view, "#finding-open-rule[href='/learnings/#{rule.id}']")
      assert has_element?(view, "#decide-fix-unhandled-nil")
      refute has_element?(view, "#decide-skip-unhandled-nil")
      assert has_element?(view, "#finish-review")

      {:ok, _user} = Users.update_user(system_scope(), user, %{role: :tester})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#finding-suppressor", "Don't flag a missing nil clause")
      refute has_element?(view, "#finding-open-rule")
    end

    # A frame goes to the client rather than through the render, because it
    # arrives several times a second and nothing else on the page moves with it.
    # A frame for a task nobody is reading is nothing to send anywhere.
    test "a frame from the browser is pushed straight to the client, and one for another task is ignored", %{
      conn: conn,
      task: task
    } do
      Repo.insert!(%BrowserSession{
        task_id: task.id,
        name: "explorer-1",
        status: :running,
        started_at: DateTime.utc_now()
      })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-browser") |> render_click()

      send(view.pid, {:browser_frame, "tsk_somebody_else", "explorer-1", "somebody else's"})
      send(view.pid, {:browser_frame, task.id, "explorer-1", "some-base64"})
      _settled = render(view)

      assert_push_event(view, "browser:frame", %{data: "some-base64"})
      refute_push_event(view, "browser:frame", %{data: "somebody else's"}, 100)
    end

    # An animated page paints dozens of frames a second, more than the socket can
    # carry, and clicks queue behind them. Only the newest of a burst follows the first.
    test "a burst of frames reaches the client as its first and its newest", %{conn: conn, task: task} do
      Repo.insert!(%BrowserSession{
        task_id: task.id,
        name: "explorer-1",
        status: :running,
        started_at: DateTime.utc_now()
      })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-browser") |> render_click()

      for data <- ["first", "second", "newest"], do: send(view.pid, {:browser_frame, task.id, "explorer-1", data})
      _settled = render(view)

      assert_push_event(view, "browser:frame", %{data: "first"})
      assert_push_event(view, "browser:frame", %{data: "newest"}, 1_000)
      refute_push_event(view, "browser:frame", %{data: "second"}, 0)
    end

    # A page that has stopped moving owes its viewer nothing, and the next change
    # on it should show at once rather than wait out a window.
    test "a frame after a quiet window goes straight to the client", %{conn: conn, task: task} do
      Repo.insert!(%BrowserSession{
        task_id: task.id,
        name: "explorer-1",
        status: :running,
        started_at: DateTime.utc_now()
      })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-browser") |> render_click()

      send(view.pid, {:browser_frame, task.id, "explorer-1", "first"})
      send(view.pid, :frame_window_closed)
      send(view.pid, {:browser_frame, task.id, "explorer-1", "after the lull"})
      _settled = render(view)

      assert_push_event(view, "browser:frame", %{data: "first"})
      assert_push_event(view, "browser:frame", %{data: "after the lull"}, 0)
    end

    # Every explorer and the demo recorder drive a browser of their own, and a page that keeps repainting
    # would send frames nobody sees. So only the browser the Browser item is open on is heard.
    test "only the browser the Browser item is open on is heard", %{conn: conn, task: task} do
      now = DateTime.utc_now()
      Repo.insert!(%BrowserSession{task_id: task.id, name: "explorer-1", status: :running, started_at: now})

      Repo.insert!(%BrowserSession{
        task_id: task.id,
        name: "demo",
        status: :running,
        started_at: DateTime.shift(now, second: 1)
      })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      Phoenix.PubSub.broadcast(
        Rail.PubSub,
        "browser:#{task.id}:explorer-1",
        {:browser_frame, task.id, "explorer-1", "unseen"}
      )

      _settled = render(view)
      refute_push_event(view, "browser:frame", %{data: "unseen"}, 100)

      view |> element("#review-item-browser") |> render_click()
      # The page subscribes once it has read the item the stage opened, on a turn of its own.
      _settled = render(view)

      Phoenix.PubSub.broadcast(
        Rail.PubSub,
        "browser:#{task.id}:explorer-1",
        {:browser_frame, task.id, "explorer-1", "explorer's"}
      )

      _settled = render(view)
      assert_push_event(view, "browser:frame", %{data: "explorer's"})

      # The page's clicks go out on the same topic for the demo recording, and the page watching it lets them pass.
      Phoenix.PubSub.broadcast(
        Rail.PubSub,
        "browser:#{task.id}:explorer-1",
        {:browser_action, task.id, "explorer-1", "click"}
      )

      assert render(view) =~ "review-item-browser"

      send(view.pid, :frame_window_closed)
      view |> element("#review-browser-demo") |> render_click()
      _settled = render(view)

      Phoenix.PubSub.broadcast(
        Rail.PubSub,
        "browser:#{task.id}:explorer-1",
        {:browser_frame, task.id, "explorer-1", "not picked"}
      )

      Phoenix.PubSub.broadcast(Rail.PubSub, "browser:#{task.id}:demo", {:browser_frame, task.id, "demo", "demo's"})
      _settled = render(view)
      assert_push_event(view, "browser:frame", %{data: "demo's"})
      refute_push_event(view, "browser:frame", %{data: "not picked"}, 100)

      send(view.pid, :frame_window_closed)
      view |> element("#review-item-findings") |> render_click()
      Phoenix.PubSub.broadcast(Rail.PubSub, "browser:#{task.id}:demo", {:browser_frame, task.id, "demo", "item closed"})
      _settled = render(view)
      refute_push_event(view, "browser:frame", %{data: "item closed"}, 100)
    end

    # Every page watching a browser gets its frames, not only the first one opened on it.
    test "a frame from the picked browser reaches two pages open on the task", %{conn: conn, task: task} do
      Repo.insert!(%BrowserSession{
        task_id: task.id,
        name: "explorer-1",
        status: :running,
        browser_context_id: "ctx",
        target_id: "tgt",
        started_at: DateTime.utc_now()
      })

      assert {:ok, one, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert {:ok, two, _html} = live(conn, ~p"/tasks/#{task.id}")

      # Each page subscribes once it has read the item its stage opened, on a turn of its own.
      for view <- [one, two] do
        view |> element("#review-item-browser") |> render_click()
        _settled = render(view)
      end

      Phoenix.PubSub.broadcast(
        Rail.PubSub,
        "browser:#{task.id}:explorer-1",
        {:browser_frame, task.id, "explorer-1", "typed"}
      )

      for view <- [one, two] do
        _settled = render(view)
        assert_push_event(view, "browser:frame", %{data: "typed"})
      end
    end

    # A browser left on a still page paints nothing more, so opening it shows the frame it holds.
    test "opening the Browser item on a browser that holds a frame shows that frame", %{conn: conn, task: task} do
      Repo.insert!(%BrowserSession{
        task_id: task.id,
        name: "explorer-1",
        status: :running,
        browser_context_id: "ctx",
        target_id: "tgt",
        started_at: DateTime.utc_now()
      })

      stub(Tools, :get_browser_frame, fn %Task{}, "explorer-1" -> "held" end)
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#review-item-browser") |> render_click()
      _settled = render(view)

      assert_push_event(view, "browser:frame", %{data: "held"})
    end

    # A frame the old browser sent before the switch must not stand in for the new one's.
    test "switching from a browser that paints to one holding a frame shows the held frame", %{
      conn: conn,
      task: task
    } do
      now = DateTime.utc_now()
      Repo.insert!(%BrowserSession{task_id: task.id, name: "explorer-1", status: :running, started_at: now})

      Repo.insert!(%BrowserSession{
        task_id: task.id,
        name: "demo",
        status: :running,
        started_at: DateTime.shift(now, second: 1)
      })

      test_pid = self()

      # The demo's frame is answered only once the old browser's late frame has reached the page.
      stub(Tools, :get_browser_frame, fn
        %Task{}, "explorer-1" ->
          nil

        %Task{}, "demo" ->
          send(test_pid, {:fetching, self()})

          receive do
            :answer -> "demo held"
          end
      end)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-browser") |> render_click()
      # The page subscribes once it has read the item the stage opened, on a turn of its own.
      _settled = render(view)

      Phoenix.PubSub.broadcast(
        Rail.PubSub,
        "browser:#{task.id}:explorer-1",
        {:browser_frame, task.id, "explorer-1", "explorer's"}
      )

      _settled = render(view)
      assert_push_event(view, "browser:frame", %{data: "explorer's"})

      view |> element("#review-browser-demo") |> render_click()
      send(view.pid, {:browser_frame, task.id, "explorer-1", "explorer's late"})
      assert_receive {:fetching, fetch}, 1_000
      _settled = render(view)
      send(fetch, :answer)

      assert_push_event(view, "browser:frame", %{data: "demo held"}, 1_000)
      refute_push_event(view, "browser:frame", %{data: "explorer's late"}, 400)
    end

    # The shared Chrome keeps a tab only while a run uses it, so one can close under a page showing it.
    test "a browser closed while the page shows it leaves the picker without a reload", %{
      conn: conn,
      task: task
    } do
      Repo.insert!(%BrowserSession{
        task_id: task.id,
        name: "explorer-1",
        status: :running,
        started_at: DateTime.utc_now()
      })

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-browser") |> render_click()
      assert has_element?(view, "#review-browser-explorer-1[aria-pressed=true]")

      :ok = Tools.stop_browser_session(task, "explorer-1")
      _settled = render(view)

      refute has_element?(view, "#review-browser-explorer-1")
      refute has_element?(view, "[data-qa=review_screencast]")
    end
  end

  describe "the questions gate" do
    setup %{project: project, run: run} do
      {:ok, dana} =
        Users.register_oauth_user(%{
          github_id: "gh_gate",
          login: "dana_gate",
          name: "Dana Okafor",
          email: "dana@gate.example"
        })

      earlier = learnings_task(project, "GATE-1")

      past = %Question{
        id: "qst_tlv_gate",
        prompt: "Indigo or blue?",
        answer: "Blue, to match the review tab.",
        status: :answered,
        answered_by_id: dana.id
      }

      {:ok, [rule]} = Learnings.record_corrections(earlier, [past])

      {:ok, blocked} =
        Pipeline.update_run(run, %{status: :blocked_on_input, stage_outcome: :in_progress, conversation_id: "sess_gate"})

      blocked = Repo.preload(blocked, task: :issue)

      first =
        Repo.insert!(%Question{
          task_id: blocked.task_id,
          run_id: blocked.id,
          prompt: "Do dismissed findings count as decided?"
        })

      second =
        Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which color is the Send button?"})

      {:ok, _by_rail} =
        first
        |> Question.changeset(%{
          answer: "Yes. Only Fix goes back.",
          status: :answered,
          answered_by_rail: true,
          suggested_learning_id: rule.id
        })
        |> Repo.update()

      {:ok, _suggested} = second |> Question.changeset(%{suggested_learning_id: rule.id}) |> Repo.update()

      %{questions: [first, second], rule: rule}
    end

    test "a question Rail answered opens with its answer in the box and whose it was, and stays Rail's until changed",
         %{conn: conn, task: task, questions: [first, _second]} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      view |> element("#question-tab-0") |> render_click()

      assert has_element?(view, "#question-tab-0[aria-label='Question 1, answered by Rail']")
      assert has_element?(view, "#question-meta", "Rail answered from Dana Okafor on")
      assert has_element?(view, "#question-meta a", "GATE-1")
      assert has_element?(view, "#answer-textarea", "Yes. Only Fix goes back.")
      refute has_element?(view, "[data-qa='rail-answer']")

      view |> form("#answer-question-form") |> render_submit()
      assert %{answered_by_rail: true, answered_by_id: nil} = Repo.reload!(first)

      view |> element("#question-tab-0") |> render_click()
      view |> form("#answer-question-form", %{"answer" => "No, only Fix."}) |> render_submit()

      assert %{answer: "No, only Fix.", answered_by_rail: false} = Repo.reload!(first)
      assert has_element?(view, "#question-tab-0[aria-label='Question 1, answered']")
    end

    test "a likely answer opens in the box, says whose it is, and is saved only by the check", %{
      conn: conn,
      task: task,
      questions: [_first, second]
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      view |> element("#question-tab-1") |> render_click()

      assert has_element?(view, "#answer-textarea", "Blue, to match the review tab.")
      refute has_element?(view, "#answer-textarea", "When asked")
      assert has_element?(view, "#question-meta", "Likely answer, from Dana Okafor on")
      assert has_element?(view, "#question-tab-1[aria-label='Question 2, not answered yet']")
      refute has_element?(view, "#send-answers-button")
      refute has_element?(view, "#likely-answer")
      refute has_element?(view, "#use-likely-answer")
      refute has_element?(view, "#answer-myself")
      assert %{status: :pending} = Repo.reload!(second)

      view |> form("#answer-question-form") |> render_submit()

      assert %{status: :answered, answer: "Blue, to match the review tab.", answered_by_rail: false} =
               Repo.reload!(second)

      assert has_element?(view, "#send-answers-button")
    end

    test "a rule a person reworded is offered as it reads now", %{conn: conn, task: task, rule: rule} do
      {:ok, _edited} = Learnings.update_learning(system_scope(), rule, %{rule: "Blue, as the review tab is."})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      view |> element("#question-tab-1") |> render_click()

      assert has_element?(view, "#answer-textarea", "Blue, as the review tab is.")
      refute has_element?(view, "#answer-textarea", "Blue, to match the review tab.")
    end
  end

  describe "a split" do
    setup %{project: project, run: run} do
      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      roles = Map.new([:plan, :engineer, :review], &{&1, elem(Roles.get_role(project_id: project.id, stage: &1), 1)})

      # Inserted with the identifiers the tests name them by. 1 waits on a person, 2 waits on 1, 3 failed.
      insert = fn identifier, title, attrs ->
        %Issue{}
        |> Issue.tracker_changeset(
          Map.merge(
            %{project_id: project.id, identifier: identifier, title: title},
            attrs
          )
        )
        |> Repo.insert!()
        |> Map.put(:project, project)
      end

      parent_issue = insert.("TLV-10", "Work on TLV-10", %{state: :todo})
      {:ok, parent} = Pipeline.create_task(parent_issue, :split)
      parent = Repo.preload(parent, [:issue, :project])

      [first, second, third] =
        children =
        for {{identifier, builds_on}, number} <- Enum.with_index([{"TLV-11", []}, {"TLV-12", [1]}, {"TLV-13", []}], 1) do
          issue =
            insert.(identifier, "Child #{identifier}", %{state: :todo, parent_id: parent_issue.id})

          {:ok, child} =
            issue.project
            |> build_task(issue, %{stage: :engineer, split_position: number, builds_on: builds_on})
            |> Ecto.Changeset.put_change(:parent_task_id, parent.id)
            |> Repo.insert()

          Repo.insert!(%Round{
            task_id: child.id,
            number: 1,
            plan: "## Implementation plan\n\nPart #{number}.",
            approved_at: DateTime.utc_now(),
            ticket: %Round.Ticket{title: "A part", description: "Its criteria."}
          })

          Repo.preload(child, [:issue, :project])
        end

      on_exit(fn -> Enum.each([parent | children], &File.rm_rf(&1.scratch_path)) end)

      {:ok, _plan} = Pipeline.update_run(run, %{task_id: parent.id})

      {:ok, first_run} =
        Pipeline.create_run(%{
          task_id: first.id,
          role_id: roles[:engineer].id,
          status: :finished,
          stage_outcome: :done,
          started_at: DateTime.utc_now()
        })

      {:ok, _failed} =
        Pipeline.create_run(%{
          task_id: third.id,
          role_id: roles[:engineer].id,
          status: :failed,
          error: "Chrome could not reach it",
          started_at: DateTime.utc_now()
        })

      %{parent: parent, first: first, second: second, third: third, roles: roles, first_run: first_run}
    end

    test "the parent opens on its Children item, right after Plan, and says how many children need attention",
         %{conn: conn, parent: parent, scope: scope} do
      assert {:ok, view, html} = live(conn, ~p"/tasks/#{parent.id}")

      assert ["review-item-issue", "review-item-plan", "review-item-children", "review-item-comments" | _rest] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#review-items [data-qa='review_item']")
               |> Floki.attribute("id")

      assert has_element?(view, "#review-item-children[aria-current='true']")
      assert has_element?(view, "#split-board")
      assert has_element?(view, "#review-item-plan[title='Plan: Approved']")
      assert has_element?(view, "[data-qa='task_status_chip']", "2 children need attention")
      refute has_element?(view, "[data-qa='task_branch_name']")
      refute has_element?(view, "#child-switcher")

      # Only the split's owner is told the children need them.
      parent.issue |> Issue.tracker_changeset(%{owner_user_id: scope.user.id}) |> Repo.update!()
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}")
      assert has_element?(view, "[data-qa='task_status_chip']", "2 children need you")

      # The split's size is what its children were estimated at.
      child_issue_ids = Repo.all(from t in Task, where: t.parent_task_id == ^parent.id, select: t.issue_id)
      Repo.update_all(from(i in Issue, where: i.id in ^child_issue_ids), set: [estimate: 2])
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}")
      assert has_element?(view, "#split-points", "#{2 * length(child_issue_ids)} points")
    end

    test "each row says where its child stands, and its action opens that child", %{
      conn: conn,
      parent: parent,
      first: first
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?item=children")

      assert has_element?(view, "#split-row-TLV-11", "Child TLV-11")
      assert has_element?(view, "#split-row-TLV-11", "starts at once")
      assert has_element?(view, "#split-row-TLV-11 [data-qa='split-row-line']", "Diff ready for review")
      assert has_element?(view, "#split-row-TLV-12", "after TLV-11")
      assert has_element?(view, "#split-row-TLV-12[data-state='waiting_on']", "Starts when TLV-11 merges")
      assert has_element?(view, "#split-row-TLV-13[data-state='failed']", "Implement failed: Chrome could not reach it")
      assert has_element?(view, "#split-row-TLV-13 [data-qa='split-row-badge']")

      view |> element("#split-action-TLV-11", "Review the diff") |> render_click()

      assert has_element?(view, "[data-qa='task_detail_title']", "Child TLV-11")
      assert has_element?(view, "#review-pane[data-item='diff']")
      assert has_element?(view, "[data-qa='task_branch_name']", first.worktree_name)
    end

    test "a child's own path lands on its parent's with it selected, and a reload keeps it", %{
      conn: conn,
      parent: parent,
      second: second
    } do
      to = ~p"/tasks/#{parent.id}?child=TLV-12"
      assert {:error, {:live_redirect, %{to: ^to}}} = live(conn, ~p"/tasks/#{second.id}")

      assert {:ok, view, _html} = live(conn, to)
      assert has_element?(view, "[data-qa='task_detail_title']", "Child TLV-12")
    end

    test "a link to a file on a child's own path keeps the file on the way to its parent's", %{
      conn: conn,
      parent: parent,
      first: first
    } do
      # Git is only ever asked through Rail.Git, so the worktree is a directory whose branch adds shipped.ex, and
      # whose history git cannot read. Rows come back unhighlighted, which the pane draws as their text.
      repo = Path.join(first.scratch_path, "worktree")
      File.mkdir_p!(repo)
      {:ok, _child} = Pipeline.update_task(first, %{worktree_path: repo})

      shipped =
        for file <-
              parse_diff("""
              diff --git a/shipped.ex b/shipped.ex
              new file mode 100644
              --- /dev/null
              +++ b/shipped.ex
              @@ -0,0 +1 @@
              +committed
              """),
            do: Map.merge(file, %{rows: Enum.map(file.rows, &Map.put(&1, :html, nil)), viewed?: false})

      stub(Git, :load_diff, fn _scope, _task, _filter, _previous -> {:ok, shipped} end)

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      stub(Git, :branch_fingerprint, fn _worktree_path ->
        %{head_sha: String.duplicate("a", 40), dirty_digest: "clean"}
      end)

      stub(Git, :worktree_dirty?, fn _worktree_path -> false end)
      stub(Git, :branch_unpushed?, fn _worktree_path -> false end)

      to = ~p"/tasks/#{parent.id}?child=TLV-11&item=diff&file=shipped.ex"

      assert {:error, {:live_redirect, %{to: ^to}}} = live(conn, ~p"/tasks/#{first.id}?item=diff&file=shipped.ex")

      assert {:ok, view, _html} = live(conn, to)
      assert has_element?(view, "#diff-scroller[data-scroll-to='shipped.ex']")
    end

    test "a link to a finding on a child's own path keeps the finding and comment on the way to its parent's", %{
      conn: conn,
      parent: parent,
      first: first
    } do
      to = ~p"/tasks/#{parent.id}?child=TLV-11&item=findings&finding=f3&comment=c1"

      assert {:error, {:live_redirect, %{to: ^to}}} =
               live(conn, ~p"/tasks/#{first.id}?item=findings&finding=f3&comment=c1")
    end

    test "a child's Review item is in its parent's URL, its own path keeps it, and a sibling opens on Findings", %{
      conn: conn,
      project: project,
      parent: parent,
      first: first,
      third: third
    } do
      {:ok, %{id: lead_id}} = Roles.get_role(project_id: project.id, stage: :review_lead)

      # Git is only ever asked through Rail.Git, so each worktree is a directory, on a branch git cannot read.
      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      for child <- [first, third] do
        worktree = Path.join(child.scratch_path, "worktree")
        Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
        {:ok, _reviewing} = Pipeline.update_task(child, %{stage: :review, worktree_path: worktree})

        {:ok, _lead} =
          Pipeline.create_run(%{
            task_id: child.id,
            role_id: lead_id,
            status: :finished,
            stage_outcome: :done,
            started_at: DateTime.utc_now()
          })
      end

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-11")
      view |> element("#review-item-demo") |> render_click()
      to = assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-11&item=demo")

      assert {:error, {:live_redirect, %{to: ^to}}} = live(conn, ~p"/tasks/#{first.id}?item=demo")
      assert {:ok, view, _html} = live(conn, to)
      assert has_element?(view, "[data-qa='task_detail_title']", "Child TLV-11")
      assert has_element?(view, "#review-pane[data-item=demo]")

      view |> element("#child-switcher-TLV-13") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-13")
      assert has_element?(view, "[data-qa='task_detail_title']", "Child TLV-13")
      assert has_element?(view, "#review-pane[data-item=findings]")
    end

    test "a child's header links the child's own issue on every item, and switching children follows", %{
      conn: conn,
      parent: parent,
      first: first,
      third: third
    } do
      for child <- [first, third] do
        url = "https://rail.test/issues/#{child.issue.identifier}"
        child.issue |> Issue.tracker_changeset(%{url: url}) |> Repo.update!()
      end

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-13")
      assert has_element?(view, "[data-qa='task_status_chip']", "failed")
      assert has_element?(view, "#task-issue-link[href='https://rail.test/issues/TLV-13']", "TLV-13")

      view |> element("#review-item-plan") |> render_click()
      assert has_element?(view, "#task-issue-link[href='https://rail.test/issues/TLV-13']", "TLV-13")

      view |> element("#child-switcher-TLV-11") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-11")
      assert has_element?(view, "#task-issue-link[href='https://rail.test/issues/TLV-11']", "TLV-11")
    end

    test "a waiting child's Plan item shows its approved part with no conversation and no branch", %{
      conn: conn,
      parent: parent
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-12&item=plan")

      assert has_element?(view, "#review-item-children")
      assert has_element?(view, "#review-item-plan[aria-current='true']")
      assert has_element?(view, "[data-qa='task_status_chip']", "Waiting on TLV-11")
      refute has_element?(view, "[data-qa='task_branch_name']")
      refute has_element?(view, "#plan-chat")
      refute has_element?(view, "#chat-input")
      assert has_element?(view, "#child-plan-approved", "Approved in TLV-10 · part 2 of 3")
      assert has_element?(view, "#child-plan-waiting", "Starts when TLV-11 merges.")
      assert has_element?(view, "#child-plan", "Part 2.")
      refute has_element?(view, "#task-approve-plan")
    end

    test "a child Review finished sits in the board's Finalize column and opens offering Ready for review, with the switcher",
         %{conn: conn, project: project, parent: parent, first: first} do
      {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
      {:ok, _first} = Pipeline.update_task(first, %{stage: :finalize, pr_number: 31})

      {:ok, _review} =
        Pipeline.create_run(%{
          task_id: first.id,
          role_id: lead.id,
          status: :finished,
          stage_outcome: :done,
          started_at: DateTime.utc_now()
        })

      assert {:ok, board, _html} = live(conn, ~p"/tasks/#{parent.id}?item=children")
      assert has_element?(board, "#split-row-TLV-11[data-state='not_ready']", "Ready to finalize")
      assert has_element?(board, "#split-action-TLV-11", "Finalize")

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-11")
      assert has_element?(view, "#task-ready-for-review", "Ready for review")
      assert has_element?(view, "#child-switcher-button", "1 of 3")
    end

    test "a child marked ready waits on a tech lead, and one merged names who merged it",
         %{conn: conn, scope: scope, project: project, parent: parent, first: first, second: second, third: third} do
      {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
      at = DateTime.utc_now()

      for child <- [first, second, third] do
        {:ok, _review} =
          Pipeline.create_run(%{
            task_id: child.id,
            role_id: lead.id,
            status: :finished,
            stage_outcome: :done,
            started_at: at
          })
      end

      marked = %{stage: :finalize, pr_number: 31, marked_ready_at: at, marked_ready_by_id: scope.user.id}
      {:ok, _first} = Pipeline.update_task(first, marked)

      merged = %{marked | stage: :merged, pr_number: 33}
      merged = Map.merge(merged, %{merged_at: at, merged_by_id: scope.user.id, merge_sha: "3c9a1f0e2b"})
      {:ok, _third} = Pipeline.update_task(third, merged)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-11")
      assert has_element?(view, "#task-waiting", "Waiting for a tech lead")
      refute has_element?(view, "#task-ready-for-review")

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-13")
      assert has_element?(view, "#task-merged", "Merged by task_live_user")

      # Merged by code before Finalize, with nobody's name on it.
      {:ok, _second} = Pipeline.update_task(second, %{stage: :merged, pr_number: 32, merged_at: at})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-12")
      assert has_element?(view, "#task-merged", "Merged by someone")
    end

    test "an approval that lands after the lead switched children shows on its own child, not the one on screen",
         %{conn: conn, scope: scope, project: project, parent: parent, first: first, second: second} do
      {:ok, lead_user} =
        Users.update_user(system_scope(), scope.user, %{
          tech_lead: true,
          github_token: "gho_lead",
          github_token_expires_at: ~U[2100-01-01 00:00:00.000000Z]
        })

      {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
      test_pid = self()

      for {child, pr_number} <- [{first, 31}, {second, 32}] do
        {:ok, _review} =
          Pipeline.create_run(%{
            task_id: child.id,
            role_id: lead.id,
            status: :finished,
            stage_outcome: :done,
            started_at: DateTime.utc_now()
          })

        {:ok, _ready} =
          Pipeline.update_task(child, %{stage: :finalize, pr_number: pr_number, marked_ready_at: DateTime.utc_now()})
      end

      {:ok, reviews} = Agent.start_link(fn -> [] end)

      Req.Test.stub(Client, fn conn ->
        case {conn.method, conn.request_path} do
          {"POST", "/app/installations/" <> _id} ->
            Req.Test.json(conn, %{"token" => "ghs_app"})

          {"GET", "/repos/example/test-seed/pulls/31/reviews"} ->
            Req.Test.json(conn, Agent.get(reviews, & &1))

          {"GET", "/repos/example/test-seed/pulls/32/reviews"} ->
            Req.Test.json(conn, [])

          # GitHub holds TLV-11's approval until the lead is looking at TLV-12.
          {"POST", "/repos/example/test-seed/pulls/31/reviews"} ->
            send(test_pid, {:approving, self()})
            receive do: (:answer -> :ok)
            review = %{"user" => %{"login" => lead_user.login}, "state" => "APPROVED"}
            Agent.update(reviews, &[Map.put(review, "submitted_at", "2026-10-11T14:40:00Z") | &1])
            Req.Test.json(conn, Map.put(review, "id", 80))
        end
      end)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-11")
      render_async(view)
      view |> element("#task-approve") |> render_click()
      assert_receive {:approving, approval}, 2_000

      view |> element("#child-switcher-TLV-12") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-12")
      assert has_element?(view, "#child-switcher-button", "2 of 3")
      assert has_element?(view, "#task-approve:not([disabled])", "Approve")

      Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{first.id}")
      send(approval, :answer)
      assert_receive {:approvals_changed, _first_id}, 2_000
      render_async(view)

      assert has_element?(view, "#task-approve:not([disabled])", "Approve")
      refute has_element?(view, "#task-approved")

      view |> element("#child-switcher-TLV-11") |> render_click()

      eventually(fn ->
        assert has_element?(view, "#task-approved", "Approved by you")
        refute has_element?(view, "#task-approve")
      end)
    end

    test "an approval that lands while a sibling not yet marked ready is shown is read again on switching back",
         %{conn: conn, scope: scope, project: project, parent: parent, first: first, second: second} do
      {:ok, lead_user} =
        Users.update_user(system_scope(), scope.user, %{
          tech_lead: true,
          github_token: "gho_lead",
          github_token_expires_at: ~U[2100-01-01 00:00:00.000000Z]
        })

      {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
      test_pid = self()

      for {child, attrs} <- [
            {first, %{stage: :finalize, pr_number: 31, marked_ready_at: DateTime.utc_now()}},
            {second, %{stage: :finalize, pr_number: 32}}
          ] do
        {:ok, _review} =
          Pipeline.create_run(%{
            task_id: child.id,
            role_id: lead.id,
            status: :finished,
            stage_outcome: :done,
            started_at: DateTime.utc_now()
          })

        {:ok, _finalizing} = Pipeline.update_task(child, attrs)
      end

      {:ok, reviews} = Agent.start_link(fn -> [] end)

      # TLV-12 is not marked ready, so its approvals are never asked for.
      Req.Test.stub(Client, fn conn ->
        case {conn.method, conn.request_path} do
          {"POST", "/app/installations/" <> _id} ->
            Req.Test.json(conn, %{"token" => "ghs_app"})

          {"GET", "/repos/example/test-seed/pulls/31/reviews"} ->
            Req.Test.json(conn, Agent.get(reviews, & &1))

          {"POST", "/repos/example/test-seed/pulls/31/reviews"} ->
            send(test_pid, {:approving, self()})
            receive do: (:answer -> :ok)
            review = %{"user" => %{"login" => lead_user.login}, "state" => "APPROVED"}
            Agent.update(reviews, &[Map.put(review, "submitted_at", "2026-10-11T14:40:00Z") | &1])
            Req.Test.json(conn, Map.put(review, "id", 1002))
        end
      end)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-11")
      render_async(view)
      view |> element("#task-approve") |> render_click()
      assert_receive {:approving, approval}, 2_000

      view |> element("#child-switcher-TLV-12") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-12")
      assert has_element?(view, "#task-ready-for-review")

      Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{first.id}")
      send(approval, :answer)
      assert_receive {:approvals_changed, _first_id}, 2_000
      render_async(view)
      refute has_element?(view, "#task-approved")
      refute has_element?(view, "#task-actions-error")

      view |> element("#child-switcher-TLV-11") |> render_click()

      eventually(fn ->
        assert has_element?(view, "#task-approved", "Approved by you")
        refute has_element?(view, "#task-approve")
      end)
    end

    test "the switcher lists every child with where it stands, and steps to its neighbors", %{
      conn: conn,
      parent: parent,
      scope: scope
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-12")

      assert has_element?(view, "#child-switcher-button", "2 of 3")
      assert has_element?(view, "#child-switcher-TLV-11", "Review the diff")
      assert has_element?(view, "#child-switcher-TLV-12[aria-current='true']", "Waiting on TLV-11")
      assert has_element?(view, "#child-switcher-TLV-13", "Implement failed")
      assert has_element?(view, "#child-switcher-all", "All children of TLV-10")
      assert has_element?(view, "#child-switcher-waiting[class*='slate']", "2 other children need attention")

      parent.issue |> Issue.tracker_changeset(%{owner_user_id: scope.user.id}) |> Repo.update!()
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-12")
      assert has_element?(view, "#child-switcher-waiting[class*='amber']", "2 other children need you")

      view |> element("#child-switcher-TLV-11") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-11")
      assert has_element?(view, "#child-switcher-button", "1 of 3")

      view |> element("a#child-next") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-12")

      view |> element("a#child-next") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-13")
      refute has_element?(view, "a#child-next")
      assert has_element?(view, "span#child-next[aria-disabled='true']")

      view |> element("a#child-previous") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-12")

      view |> element("#child-switcher-all") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?item=children")
      assert has_element?(view, "#split-board")

      view |> element("#split-open-TLV-12") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-12")
    end

    test "a selected child's items keep it in the URL, and its Children item shows its parent's board", %{
      conn: conn,
      parent: parent
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-11")

      assert has_element?(view, "#child-switcher")

      view |> element("#review-item-issue") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-11&item=issue")

      view |> element("#review-item-children") |> render_click()

      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-11&item=children")
      assert has_element?(view, "#split-board")
      assert has_element?(view, "#split-row-TLV-12")
    end

    test "a child moving on or merging updates its row without a reload", %{
      conn: conn,
      parent: parent,
      first: first,
      first_run: first_run
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?item=children")

      {:ok, _running} = Pipeline.update_run(first_run, %{status: :running, stage_outcome: :in_progress})
      send(view.pid, {:pipeline_changed, first.id})
      assert has_element?(view, "#split-row-TLV-11[data-state='running']")

      first.issue |> Issue.tracker_changeset(%{state: :done, completed_at: DateTime.utc_now(:second)}) |> Repo.update!()
      send(view.pid, {:issue_changed, first.issue_id})
      assert has_element?(view, "#split-row-TLV-11[data-state='merged']", "Merged")

      send(view.pid, {:pipeline_changed, "tsk_elsewhere"})
      send(view.pid, {:issue_changed, "iss_elsewhere"})
      send(view.pid, {:issue_created, "iss_elsewhere"})
      assert has_element?(view, "#split-board")
    end

    test "a parent whose children have all merged reads Merged", %{conn: conn, parent: parent} do
      {:ok, _merged} = Pipeline.update_task(parent, %{stage: :merged})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}")

      assert has_element?(view, "[data-qa='task_status_chip']", "2 children need attention")

      for child <- Pipeline.list_tasks(parent_task_id: parent.id, preload: [:issue]) do
        child.issue |> Issue.tracker_changeset(%{completed_at: DateTime.utc_now(:second)}) |> Repo.update!()
      end

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}")
      assert has_element?(view, "[data-qa='task_status_chip']", "Merged")
    end

    test "the switcher sits above a child's title whichever agent the conversation reads", %{
      conn: conn,
      parent: parent,
      first: first,
      project: project
    } do
      for stage <- [:review_lead, :qa] do
        {:ok, role} = Roles.get_role(project_id: project.id, stage: stage)

        {:ok, _run} =
          Pipeline.create_run(%{task_id: first.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

        assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-11&item=plan&agent=#{stage}")
        assert has_element?(view, "#conversation-role-#{role.id}")
        assert has_element?(view, "#child-switcher", "1 of 3")
      end
    end

    test "with nobody waiting the parent reads Plan approved", %{
      conn: conn,
      parent: parent,
      first_run: first_run,
      third: third
    } do
      third_run = Repo.get_by!(Run, task_id: third.id)
      {:ok, _running} = Pipeline.update_run(first_run, %{status: :running, stage_outcome: :in_progress})
      {:ok, _waiting} = Pipeline.update_run(third_run, %{status: :waiting_for_resources, error: nil})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}")
      assert has_element?(view, "[data-qa='task_status_chip']", "Plan approved")
    end

    test "a child's pending questions are counted on its row and in the switcher", %{
      conn: conn,
      parent: parent,
      first_run: first_run
    } do
      {:ok, blocked} = Pipeline.update_run(first_run, %{status: :blocked_on_input, stage_outcome: :in_progress})
      blocked = Repo.preload(blocked, task: :issue)
      Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Which region?"})

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?item=children")
      assert has_element?(view, "#split-row-TLV-11 [data-qa='split-row-badge']", "1")
      assert has_element?(view, "#split-action-TLV-11", "Answer")

      # The engineer's question is answered in its own conversation, which Answer opens.
      view |> element("#split-action-TLV-11") |> render_click()
      assert_patch(view, ~p"/tasks/#{parent.id}?child=TLV-11&item=plan&agent=engineer")
      assert has_element?(view, "[data-qa='question-card'] #question-prompt", "Which region?")

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-12")
      assert has_element?(view, "#child-switcher-TLV-11 [aria-label='1 waiting on you']", "1")
    end

    test "an unowned child is owned through its parent: no Claim, and its owner cannot be changed", %{
      conn: conn,
      parent: parent,
      first: first,
      scope: scope
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-11&item=issue")

      refute has_element?(view, "#claim-task")
      assert has_element?(view, "#issue-owner", "Unassigned")
      refute has_element?(view, "#issue-owner-menu")

      render_hook(view, "assign", %{"user_id" => scope.user.id})
      assert %Issue{owner_user_id: nil} = Repo.reload!(first.issue)

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}")
      assert has_element?(view, "#claim-task")
    end

    test "neither a split parent nor its child offers Discard or Clean up", %{conn: conn, parent: parent} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-11")
      refute has_element?(view, "#discard-task")
      refute has_element?(view, "#cleanup-task")

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}")
      refute has_element?(view, "#discard-task")
      refute has_element?(view, "#cleanup-task")
    end

    test "a child building on a canceled sibling reads Blocked by it, on its row and in its header", %{
      conn: conn,
      parent: parent,
      first: first
    } do
      first.issue |> Issue.tracker_changeset(%{state: :canceled}) |> Repo.update!()

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?item=children")
      assert has_element?(view, "#split-row-TLV-12[data-state='blocked_by_canceled']", "TLV-11 was canceled")

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=TLV-12")
      assert has_element?(view, "[data-qa='task_status_chip']", "Blocked by TLV-11")
      refute has_element?(view, "[data-qa='task_branch_name']")
    end

    test "a task with no split has no Children item and no switcher", %{conn: conn, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#review-items")
      refute has_element?(view, "#review-item-children")
      refute has_element?(view, "#child-switcher")
    end
  end

  describe "a custom stage" do
    setup %{project: project} do
      stages = [
        %IssueStage{stage: :custom, name: "Missing strings", prompt: "List the keys with no translation."},
        %IssueStage{stage: :plan},
        %IssueStage{stage: :engineer},
        %IssueStage{stage: :review}
      ]

      {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Translation sync", stages: stages})
      {:ok, task} = Pipeline.create_task(issue, {:custom, "Missing strings"})
      # Git is only ever asked through Rail.Git, so the worktree is a directory, on a branch git cannot read.
      worktree = Path.join(task.scratch_path, "worktree")
      Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
      {:ok, task} = Pipeline.update_task(task, %{worktree_path: worktree})
      on_exit(fn -> File.rm_rf(task.scratch_path) end)

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      stub(Git, :branch_fingerprint, fn _worktree_path -> nil end)
      {:ok, role} = Roles.get_custom_stage_role(project.id, "Missing strings")

      {:ok, run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: role.id,
          status: :finished,
          conversation_id: "sess_task_live_custom",
          started_at: DateTime.utc_now()
        })

      %{task: task, run: run}
    end

    test "the task opens on the stage's item, which reads running, shows no file yet and takes a message", %{
      conn: conn,
      task: task,
      run: run
    } do
      {:ok, _working} = Pipeline.update_run(run, %{status: :running})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#review-item-stage-1[aria-current='true'][title='Missing strings: running']")
      assert has_element?(view, "#custom-stage-no-output", "No file yet")
      assert has_element?(view, "#custom-stage-no-output", "The markdown Missing strings saves shows here.")
      assert has_element?(view, "#task-status-chip", "Missing strings running")
      assert has_element?(view, "#plan-chat #conversation-tab-root")

      view |> with_target("#conversation-tab-root") |> render_click("send_chat", %{"message" => "Also French."})
      assert %Run{pending_chat: "Also French."} = Repo.reload!(run)
    end

    test "a saved file shows with when and who gets it, and Approve moves the task on and closes the stage", %{
      conn: conn,
      task: task
    } do
      {:ok, _saved} = Pipeline.save_stage_output(task, %{markdown: "## Missing strings\n\n12 keys have no German entry."})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#custom-stage-saved", "Plan, Implement and Review get this file once you approve it")
      assert has_element?(view, "#custom-stage-output", "12 keys have no German entry.")
      assert has_element?(view, "#review-item-stage-1[title='Missing strings: waiting on you']")
      assert has_element?(view, "#task-status-chip", "Review Missing strings")

      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned, task: task}} end)
      view |> element("#approve-custom-stage") |> render_click()

      assert %Task{stage: :plan} = Repo.reload!(task)
      assert_patch(view, ~p"/tasks/#{task.id}?item=plan")
      refute has_element?(view, "#approve-custom-stage")

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=stage-1")
      assert has_element?(view, "#review-item-stage-1[title='Missing strings: approved']")
      assert has_element?(view, "#custom-stage-saved", "Plan, Implement and Review get this file")
      refute has_element?(view, "#custom-stage-saved", "once you approve it")
      assert has_element?(view, "#conversation-closed", "Missing strings was approved, so this conversation is closed.")
      refute has_element?(view, "[data-qa=line_comment_add]")
    end

    test "a line of the file takes a comment, which Send delivers to the stage's agent, and a revised save replaces it",
         %{conn: conn, scope: scope, task: task, run: run} do
      {:ok, _saved} = Pipeline.save_stage_output(task, %{markdown: "12 keys have no German entry."})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=stage-1")
      key = "paragraph-#{:erlang.phash2({"12 keys have no German entry.", 1})}"

      view |> element("#line-output-#{key} [data-qa=line_comment_add]") |> render_click()
      view |> form("#document-comment-form-#{key}", %{"body" => "Say which screens."}) |> render_submit()

      assert has_element?(view, "#line-output-#{key} + [data-qa=line_comments]", "Not sent")
      assert has_element?(view, "#line-output-#{key} + [data-qa=line_comments]", "Say which screens.")
      render(view)
      assert has_element?(view, "#send-plan-comments", "Send 1 comment")

      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned, task: task}} end)
      view |> element("#send-plan-comments") |> render_click()

      assert [_sent | _rest] = Pipeline.list_run_events(run)
      assert [] = Pipeline.list_plan_comments(scope, task)

      {:ok, _revised} = Pipeline.save_stage_output(task, %{markdown: "12 keys, on the settings and dispatch screens."})
      render(view)
      assert has_element?(view, "#custom-stage-output", "12 keys, on the settings and dispatch screens.")
      refute has_element?(view, "#custom-stage-output", "12 keys have no German entry.")
    end

    test "a line's box takes a pasted picture and saves a comment of it alone, which shows under the line",
         %{conn: conn, scope: scope, task: task} do
      {:ok, _saved} = Pipeline.save_stage_output(task, %{markdown: "12 keys have no German entry."})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=stage-1")
      key = "paragraph-#{:erlang.phash2({"12 keys have no German entry.", 1})}"

      view |> element("#line-output-#{key} [data-qa=line_comment_add]") |> render_click()

      view
      |> file_input("#document-comment-form-#{key}", :comment_images, [
        %{name: "screen.png", content: "png bytes", type: "image/png"}
      ])
      |> render_upload("screen.png")

      assert has_element?(
               view,
               "#document-comment-form-#{key} [data-qa=document_comment_attachments] [title='screen.png']"
             )

      view |> form("#document-comment-form-#{key}", %{"body" => ""}) |> render_submit()

      assert [%PlanComment{target: :output, body: "", images: [file]}] = Pipeline.list_plan_comments(scope, task)
      assert File.read!(Path.join([task.scratch_path, "attachments", file])) == "png bytes"
      refute has_element?(view, "#document-comment-form-#{key}")

      assert has_element?(
               view,
               "#line-output-#{key} + [data-qa=line_comments] [data-qa=comment-images] img[src='/tasks/#{task.id}/attachments/#{file}']"
             )

      # Cancel drops a picture still waiting, so the next box opens empty.
      view |> element("#line-output-#{key} [data-qa=line_comment_add]") |> render_click()

      view
      |> file_input("#document-comment-form-#{key}", :comment_images, [
        %{name: "other.png", content: "other", type: "image/png"}
      ])
      |> render_upload("other.png")

      view |> element("#document-comment-form-#{key} [data-qa=document_comment_cancel]") |> render_click()
      view |> element("#line-output-#{key} [data-qa=line_comment_add]") |> render_click()
      refute has_element?(view, "#document-comment-form-#{key} [data-qa=document_comment_attachments]")
    end

    test "a line's box refuses a file that is not a picture, drops a removed one, waits on one uploading, and closes on approval",
         %{conn: conn, scope: scope, task: task, run: run} do
      {:ok, _saved} = Pipeline.save_stage_output(task, %{markdown: "12 keys have no German entry."})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=stage-1")
      key = "paragraph-#{:erlang.phash2({"12 keys have no German entry.", 1})}"
      box = "#document-comment-form-#{key}"

      view |> element("#line-output-#{key} [data-qa=line_comment_add]") |> render_click()

      view
      |> file_input(box, :comment_images, [%{name: "notes.txt", content: "text", type: "text/plain"}])
      |> preflight_upload()

      view |> form(box) |> render_change(%{"_target" => ["comment_images"]})
      assert has_element?(view, "#{box} [role='alert']", "notes.txt is not a PNG, JPEG, GIF or WebP picture.")
      refute has_element?(view, "#{box} [data-qa=document_comment_attachments]")

      view
      |> file_input(box, :comment_images, [%{name: "screen.png", content: "png bytes", type: "image/png"}])
      |> render_upload("screen.png")

      view |> element("#{box} [data-qa=document_comment_attachments] [data-qa='image-chip-remove']") |> render_click()
      refute has_element?(view, "#{box} [data-qa=document_comment_attachments]")
      refute has_element?(view, "#{box} [role='alert']")

      # Half uploaded, Save leaves the box as it is until the picture is in.
      picture =
        file_input(view, box, :comment_images, [%{name: "half.png", content: "png bytes!", type: "image/png"}])

      render_upload(picture, "half.png", 50)
      view |> form(box, %{"body" => "This screen."}) |> render_submit()
      assert [] = Pipeline.list_plan_comments(scope, task)
      assert has_element?(view, box)

      # Another tab approves the file, so the open box and the picture waiting in it go.
      {:ok, _latched} = Pipeline.update_run(run, %{stage_outcome: :done})
      send(view.pid, :task_changed)
      render(view)
      assert has_element?(view, "#custom-stage-output", "12 keys have no German entry.")
      refute has_element?(view, box)
      refute has_element?(view, "#line-output-#{key} [data-qa=line_comment_add]")
    end

    test "a comment box keeps a blank comment open, cancels, and a saved comment can be removed, from code and tables too",
         %{conn: conn, task: task, run: run} do
      markdown = "Keys:\n\n```\ndispatch.route.eta_late\n```\n\n| Key | German |\n| --- | --- |\n| eta_late | none |\n"
      {:ok, _saved} = Pipeline.save_stage_output(task, %{markdown: markdown})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=stage-1")
      key = "paragraph-#{:erlang.phash2({"Keys:", 1})}"

      assert has_element?(view, "#custom-stage-output [data-kind=code]", "dispatch.route.eta_late")
      assert has_element?(view, "#custom-stage-output [data-kind=table_row]", "eta_late")

      view |> element("#line-output-#{key} [data-qa=line_comment_add]") |> render_click()
      view |> form("#document-comment-form-#{key}", %{"body" => "Half"}) |> render_change()
      view |> form("#document-comment-form-#{key}", %{"body" => " "}) |> render_submit()
      assert has_element?(view, "#document-comment-form-#{key}")

      view |> element("#document-comment-form-#{key} [data-qa=document_comment_cancel]") |> render_click()
      refute has_element?(view, "#document-comment-form-#{key}")

      view |> element("#line-output-#{key} [data-qa=line_comment_add]") |> render_click()
      view |> form("#document-comment-form-#{key}", %{"body" => "Group them by screen."}) |> render_submit()
      render(view)
      view |> element("#plan-comment-tray-fold") |> render_click()
      assert has_element?(view, "#plan-comment-tray", "Missing strings")

      view |> element("#line-output-#{key} + [data-qa=line_comments] [phx-click=remove_plan_comment]") |> render_click()
      refute has_element?(view, "[data-qa=document_comment]")

      # A page drawn before the comment was removed elsewhere, or the file was approved, takes nothing.
      custom = "#custom-stage-1"
      view |> with_target(custom) |> render_click("remove_plan_comment", %{"id" => "pcm_gone"})
      view |> with_target(custom) |> render_click("change_plan_comment", %{"body" => "No box."})
      view |> with_target(custom) |> render_click("save_plan_comment", %{"body" => "No box."})
      view |> with_target(custom) |> render_click("open_document_comment", %{"doc" => "output", "key" => "gone"})
      refute has_element?(view, "[data-qa=document_comment_form]")

      view |> element("#line-output-#{key} [data-qa=line_comment_add]") |> render_click()
      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [conversation_id: nil])
      view |> form("#document-comment-form-#{key}", %{"body" => "Nobody to send it to."}) |> render_submit()
      assert has_element?(view, "#custom-stage-1-error", "This stage cannot take a comment until it can be messaged.")

      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [conversation_id: "sess_task_live_custom"])
      render(view)
      view |> element("#line-output-#{key} [data-qa=line_comment_add]") |> render_click()
      {:ok, _moved} = Pipeline.update_task(task, %{stage: :review})
      view |> form("#document-comment-form-#{key}", %{"body" => "Too late."}) |> render_submit()
      assert has_element?(view, "#custom-stage-1-error", "This stage's file was approved, so it takes no more comments.")
    end

    test "the reader's own unsent comments hold Approve until they are removed, and an Approve sent anyway is refused",
         %{conn: conn, scope: scope, task: task, run: run} do
      {:ok, _saved} = Pipeline.save_stage_output(task, %{markdown: "12 keys have no German entry."})

      [first_id, second_id] =
        for body <- ["Say which screens.", "Group them by screen."] do
          {:ok, %{id: id}} =
            Pipeline.create_plan_comment(scope, run, %{
              target: :output,
              body: body,
              element_kind: :paragraph,
              element_label: "Paragraph 1",
              element_occurrence: 1,
              element_text: "12 keys have no German entry."
            })

          id
        end

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#approve-custom-stage[disabled][title='Send or remove your 2 unsent comments first.']")

      reject(Tools, :start_os_process, 2)
      view |> with_target("#task-detail") |> render_click("approve_stage_output", %{})
      assert has_element?(view, "#review-error", "Send or remove your 2 unsent comments first.")
      assert %Task{stage: :custom} = Repo.reload!(task)

      render(view)
      view |> element("#plan-comment-tray-fold") |> render_click()
      view |> element("#remove-plan-comment-#{first_id}") |> render_click()
      render(view)
      assert has_element?(view, "#approve-custom-stage[disabled][title='Send or remove your unsent comment first.']")

      view |> element("#remove-plan-comment-#{second_id}") |> render_click()
      render(view)
      assert has_element?(view, "#approve-custom-stage")
      refute has_element?(view, "#approve-custom-stage[disabled]")
    end

    test "Approve says why it did nothing on a page drawn before the file, before another tab's Approve, or after it", %{
      conn: conn,
      task: task,
      run: run
    } do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      detail = with_target(view, "#task-detail")

      render_click(detail, "approve_stage_output", %{})
      assert has_element?(view, "#review-error", "Nothing is saved to approve yet.")

      {:ok, _saved} = Pipeline.save_stage_output(task, %{markdown: "12 keys."})
      {:ok, _latched} = Pipeline.update_run(run, %{stage_outcome: :done})
      render_click(detail, "approve_stage_output", %{})
      assert has_element?(view, "#review-error", "That stage was already approved.")

      {:ok, _moved} = Pipeline.update_task(task, %{stage: :plan})
      render_click(detail, "approve_stage_output", %{})
      assert has_element?(view, "#review-error", "That stage was already approved.")

      # Once the page itself has heard the task moved on, it asks nothing.
      send(view.pid, :task_changed)
      render(view)
      reject(Pipeline, :approve_stage_output, 2)
      render_click(detail, "approve_stage_output", %{})
      assert has_element?(view, "#review-error", "That stage was already approved.")
    end

    test "a turn that saved no file, a failed run and a question each say so on the stage's item", %{
      conn: conn,
      task: task,
      run: run
    } do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#review-item-stage-1[title='Missing strings: no file saved']")
      assert has_element?(view, "#custom-stage-no-output", "Finished without saving its file")
      assert has_element?(view, "#custom-stage-no-output", "Message Missing strings to pick up where it left off.")
      assert has_element?(view, "#task-status-chip", "Missing strings needs you")

      {:ok, _failed} = Pipeline.update_run(run, %{error: "It broke."})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#review-item-stage-1[title='Missing strings: failed']")

      {:ok, _blocked} = Pipeline.update_run(run, %{error: nil, status: :blocked_on_input})
      Repo.insert!(%Question{task_id: task.id, run_id: run.id, prompt: "German only, or French too?"})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      assert has_element?(view, "#review-item-stage-1[title='Missing strings: needs an answer']")
      assert has_element?(view, "#review-item-stage-1 [data-qa='review_item_badge']", "1")
      refute has_element?(view, "#review-item-plan [data-qa='review_item_badge']")
      assert has_element?(view, "#plan-chat [data-qa='question-card']", "German only, or French too?")
    end

    test "a workflow's task names the custom stage in its sequence, and a hand-filed task has no custom stage item", %{
      conn: conn,
      project: project,
      task: task
    } do
      workflow =
        Repo.insert!(%Workflow{
          project_id: project.id,
          path: ".rail/workflows/translation-sync.yml",
          definition: %WorkflowDefinition{name: "Translation sync", schedule: "0 3 * * *", instructions: "Sync."},
          next_run_at: ~U[2026-10-12 03:00:00Z]
        })

      Repo.preload(task, :issue).issue |> Ecto.Changeset.change(workflow_id: workflow.id) |> Repo.update!()
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert view |> element("#task-stage-sequence-stages") |> render() |> Floki.parse_fragment!() |> Floki.text() ==
               "Missing strings › Plan › Implement › Review"
    end

    test "a hand-filed task has no custom stage item, and a URL naming none opens what the task waits on", %{
      conn: conn,
      issue: hand_filed,
      task: task
    } do
      hand_task = Repo.get_by!(Task, issue_id: hand_filed.id)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{hand_task.id}?item=stage-1")
      refute has_element?(view, "[id^='review-item-stage-']")
      assert has_element?(view, "#review-item-plan[aria-current='true']")

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=stage-9")
      assert has_element?(view, "#review-item-stage-1[aria-current='true']")
    end

    test "clicking the stage's item from another item opens its file", %{conn: conn, task: task} do
      {:ok, _saved} = Pipeline.save_stage_output(task, %{markdown: "12 keys have no German entry."})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")

      view |> element("#review-item-stage-1") |> render_click()

      assert_patch(view, ~p"/tasks/#{task.id}?item=stage-1")
      assert has_element?(view, "#review-item-stage-1[aria-current='true']")
      assert has_element?(view, "#custom-stage-output", "12 keys have no German entry.")
    end

    test "the Comments item names the stage on a comment on its file and a message to its agent, and opens the stage", %{
      conn: conn,
      scope: scope,
      task: task,
      run: run
    } do
      {:ok, _saved} = Pipeline.save_stage_output(task, %{markdown: "12 keys have no German entry."})

      {:ok, %{id: comment_id}} =
        Pipeline.create_plan_comment(scope, run, %{
          target: :output,
          body: "Say which screens.",
          element_kind: :paragraph,
          element_label: "Paragraph 1",
          element_occurrence: 1,
          element_text: "12 keys have no German entry."
        })

      [%{id: message_id}] = Pipeline.append_run_events(run.id, nil, ["[human:#{scope.user.id}] Also French."])
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")

      assert has_element?(view, "#comment-#{comment_id}", "Missing strings")
      assert has_element?(view, "#comment-#{comment_id}", "Paragraph 1")
      assert has_element?(view, "#comment-#{comment_id} [data-qa=comment_opens]", "Open in Missing strings")
      assert has_element?(view, "#comment-#{message_id}", "Missing strings")

      view |> element("#comment-#{comment_id}") |> render_click()
      assert_patch(view, ~p"/tasks/#{task.id}?item=stage-1")
      assert has_element?(view, "#review-item-stage-1[aria-current='true']")

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")
      view |> element("#comment-#{message_id}") |> render_click()
      assert_patch(view, ~p"/tasks/#{task.id}?item=stage-1")
      assert has_element?(view, "#review-item-stage-1[aria-current='true']")

      # A row from before comments named their stage opens nothing, leaving the list where it is.
      Repo.update_all(from(c in PlanComment, where: c.id == ^comment_id), set: [custom_stage: nil])
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")
      assert has_element?(view, "#comment-#{comment_id} [data-qa=comment_opens]", "Open its stage")
      view |> element("#comment-#{comment_id}") |> render_click()
      assert has_element?(view, "#review-item-comments[aria-current='true']")
    end
  end

  describe "the Comments item" do
    setup %{project: project, task: task, run: run} do
      {:ok, lead_role} = Roles.get_role(project_id: project.id, stage: :review_lead)
      # Git is only ever asked through Rail.Git, so the worktree is a directory, on one commit with no history.
      worktree = Path.join(task.scratch_path, "worktree")
      Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
      {:ok, task} = Pipeline.update_task(task, %{stage: :review, worktree_path: worktree})

      stub(Git, :branch_fingerprint, fn _worktree_path ->
        %{head_sha: String.duplicate("b", 40), dirty_digest: "clean"}
      end)

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      {:ok, plan_run} = Pipeline.update_run(run, %{conversation_id: "sess_comments_plan"})
      {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Comments", description: "- List every comment."})
      {:ok, _plan} = Pipeline.save_plan(task, %{plan: @plan})
      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

      {:ok, lead_run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: lead_role.id,
          status: :finished,
          stage_outcome: :done,
          conversation_id: "sess_comments_lead",
          started_at: DateTime.utc_now()
        })

      {:ok, grace} =
        Users.register_oauth_user(%{
          github_id: "gh_task_live_grace",
          login: "grace_task_live",
          name: "Grace",
          email: "grace_task_live@example.com"
        })

      %{task: task, plan_run: plan_run, lead_run: lead_run, grace: Scope.for_user(grace)}
    end

    test "a message another person sends while the run works, so it is queued, appears without a reload", %{
      conn: conn,
      task: task,
      lead_run: lead_run,
      grace: grace
    } do
      {:ok, working} = Pipeline.update_run(lead_run, %{status: :running, stage_outcome: :in_progress})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")
      assert has_element?(view, "#comments-empty")

      {:ok, :queued, _run} = Pipeline.send_message(grace, working, "Check the tray.")
      _settled = render(view)

      assert has_element?(view, "[data-qa=comment_row] [data-qa=comment_body]", "Check the tray.")
      assert has_element?(view, "[data-qa=comment_row] [data-qa=comment_author]", "Grace")
    end

    test "another person's Review Send adds their screen comment without a reload", %{
      conn: conn,
      task: task,
      lead_run: lead_run,
      grace: grace
    } do
      folder = Path.join([task.scratch_path, "qa", "screens", "tray"])
      File.mkdir_p!(folder)
      File.write!(Path.join(folder, "1.jpg"), "jpeg")
      {:ok, _shot} = Pipeline.save_screen(task, %{key: "tray", label: "Tray", file: "screens/tray/1.jpg"})
      {:ok, _pass} = Pipeline.save_review(task)
      {:ok, %{id: id}} = Pipeline.create_screen_comment(grace, task, %{"key" => "tray", "body" => "Fold it."})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")
      refute has_element?(view, "#comment-#{id}")

      {:ok, _resumed} = Pipeline.start_fix_round(grace, lead_run)
      _settled = render(view)

      assert has_element?(view, "#comment-#{id} [data-qa=comment_body]", "Fold it.")
      assert has_element?(view, "#comment-#{id} [data-qa=comment_author]", "Grace")
    end

    test "clicking a ticket comment opens the Plan item on the Ticket tab, not the Plan tab, and the URL keeps round 1",
         %{conn: conn, task: task, plan_run: plan_run, scope: scope} do
      attrs = %{
        target: :ticket,
        element_kind: :list_item,
        element_label: "Item 1",
        element_occurrence: 1,
        element_text: "List every comment.",
        body: "Say which comments."
      }

      {:ok, %{id: id}} = Pipeline.create_plan_comment(scope, plan_run, attrs)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")

      assert has_element?(view, "#comment-#{id}", "Ticket")
      view |> element("#comment-#{id}") |> render_click()

      assert_patch(view, ~p"/tasks/#{task.id}?item=plan&round=1")
      assert has_element?(view, "#review-pane[data-item=plan] #plan-tab-ticket[aria-selected='true']")
      assert has_element?(view, "#plan-section-ticket:not(.hidden)")
      assert has_element?(view, "#plan-section-plan.hidden")
    end

    test "clicking a Plan conversation message on a task at Review opens Plan's conversation, not the lead's", %{
      conn: conn,
      task: task,
      plan_run: plan_run,
      scope: scope
    } do
      [%{id: id}] = Pipeline.append_run_events(plan_run.id, nil, ["[human:#{scope.user.id}] Keep it short."])
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")

      assert has_element?(view, "#comment-#{id} [data-qa=comment_author]", "You")
      view |> element("#comment-#{id}") |> render_click()

      assert_patch(view, ~p"/tasks/#{task.id}?item=plan&agent=plan")
      assert has_element?(view, "#review-pane[data-item=plan] #conversation-agent-plan[aria-current='true']")
      assert has_element?(view, "#plan-chat", "Keep it short.")
    end
  end
end
