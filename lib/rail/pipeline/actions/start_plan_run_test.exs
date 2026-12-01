defmodule Rail.Pipeline.Actions.StartPlanRunTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  import Ecto.Query

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Issues.Schemas.Comment
  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Workers.AdvanceTrackerState
  alias Rail.Issues.Workers.SyncIssue
  alias Rail.Learnings
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.PlanCommentCapture
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Roles.Schemas.Role
  alias Rail.Scope
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users

  @moduletag :real_update_plan_branch

  # Its own project, because starting a run adds a worktree to its clone.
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

  setup do
    scope = system_scope()
    clone_path = Path.join(System.tmp_dir!(), "rail_start_plan_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(clone_path) end)
    Req.Test.stub(Rail.GitHub.Client, &Req.Test.json(&1, %{"token" => "ghs_token"}))

    {:ok, project} =
      Projects.create_project(scope, %{
        name: "Start Plan Project",
        github_repo: "org/start-plan",
        github_installation_id: 7002,
        key: "SPL",
        default_branch: "main",
        clone_path: clone_path
      })

    roles =
      for {stage, model} <- [
            plan: "claude-opus-5-5"
          ],
          into: %{} do
        {:ok, role} =
          Roles.create_role(scope, project, %{
            cli: :claude,
            stage: stage,
            name: "#{stage} role",
            model: model,
            system_prompt: "You are the #{stage} agent."
          })

        {stage, role}
      end

    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{
        title: "Attachments follow their source document",
        description: "Attachments follow their source document"
      })

    # Git is only ever asked through Rail.Git, so a worktree is a plain directory where the task says it goes, on the
    # commit whose sha is all a's, and the repo has no prompts of its own.
    stub(Git, :get_or_create_worktree, fn %Project{clone_path: ^clone_path}, %Task{worktree_path: path} ->
      File.mkdir_p!(path)
      {:ok, path}
    end)

    stub(Git, :branch_fingerprint, fn _path ->
      %{head_sha: String.duplicate("a", 40), dirty_digest: String.duplicate("0", 64)}
    end)

    stub(Git, :read_default_branch_file, fn %Project{clone_path: ^clone_path}, path ->
      {:error, "fatal: path '#{path}' does not exist in 'refs/remotes/origin/main'"}
    end)

    %{project: project, roles: roles, issue: issue}
  end

  test "in a sandbox the page loads Rail's kit from the copy in the task's scratch folder", %{issue: issue} do
    stub(Rail, :sandbox_runtime, fn -> :docker end)
    test_pid = self()

    expect(Tools, :start_os_process, fn %Run{} = run, ["-p", prompt | _flags] ->
      send(test_pid, {:prompt, prompt})
      {:ok, %OsProcess{task_id: run.task_id, run: run, task: run.task}}
    end)

    assert {:ok, %OsProcess{task_id: task_id}} = Pipeline.start_plan_run(system_scope(), issue)
    %Task{scratch_path: scratch_path} = Repo.get!(Task, task_id)
    assert_received {:prompt, prompt}
    assert prompt =~ ~s(<script src="file://#{scratch_path}/design-kit/tailwind.js"></script>)
    refute prompt =~ "http://localhost"
  end

  test "creates the task at Plan, queues its advance and spawns one process that has its plan checked", %{
    roles: %{plan: %Role{id: role_id}},
    issue: %Issue{id: issue_id} = issue
  } do
    Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")
    stub(RailWeb.Endpoint, :url, fn -> "https://rail.example.com" end)
    kit = "http://localhost:#{RailWeb.Endpoint.config(:http)[:port]}/design-kit"

    Repo.insert!(%Comment{
      issue_id: issue_id,
      author_name: "Ana",
      body: "It only happens on Sysco bills."
    })

    expect(Tools, :start_os_process, fn %Run{role_id: ^role_id, status: :running} = run, argv ->
      assert ["-p", prompt, "--model", "claude-opus-5-5", "--effort", "high" | _flags] = argv
      assert prompt =~ "You run Rail's Plan step"
      assert prompt =~ "You write all three yourself, and save them with Rail's tools."
      assert prompt =~ "1. The ticket first. Save it with `save_plan`"
      assert prompt =~ "three options, each saved with `save_design_option`"
      assert prompt =~ "skip them and say so in one line"
      assert prompt =~ "which one you recommend and why"
      assert prompt =~ "4. Have the plan checked in the turn that first saves it"
      assert prompt =~ "Start one subagent on a clean context to read it against the code."
      assert prompt =~ "an acceptance criterion no step delivers"
      assert prompt =~ "After that, check again only in a turn that changes the plan substantially"
      assert prompt =~ "A fix the plan check brings is the one change a line nobody commented on can take."
      assert prompt =~ "A part you leave out of a save stays as the last save left it"
      assert prompt =~ "carry it everywhere it reaches before your turn ends"
      assert prompt =~ ~s(A pick arrives as a message that says only "I picked <title> \(<key>\).")
      assert prompt =~ "One round per turn."
      assert prompt =~ "Nothing is saved yet."
      assert prompt =~ "title: Attachments follow their source document"
      assert prompt =~ ~s(<comment author="Ana")
      assert prompt =~ ~s(<script src="#{kit}/tailwind.js"></script>)
      assert prompt =~ ~s(<link rel="stylesheet" href="#{kit}/phosphor.css">)

      refute "--agents" in argv
      refute prompt =~ "may come from a CDN"
      refute prompt =~ "https://rail.example.com/design-kit"

      {:ok, %OsProcess{task_id: run.task_id, run: run, task: run.task}}
    end)

    assert {:ok, %OsProcess{task_id: task_id, run: %Run{role_id: ^role_id}}} =
             Pipeline.start_plan_run(system_scope(), issue)

    assert %Task{stage: :plan, worktree_path: worktree_path, scratch_path: scratch_path} = Repo.get!(Task, task_id)
    assert File.dir?(worktree_path)
    assert File.dir?(Path.join(scratch_path, "design"))
    assert [%Run{role_id: ^role_id}] = Repo.all(from r in Run, where: r.task_id == ^task_id)
    assert_enqueued(worker: AdvanceTrackerState, args: %{issue_id: issue_id})
    assert_received {:pipeline_changed, ^task_id}
  end

  # Plan draws its options from the running app at the app's own fidelity, never from the code alone.
  test "the brief has Plan look at the running app first and draw each option as the real screen", %{issue: issue} do
    expect(Tools, :start_os_process, fn %Run{} = run, ["-p", prompt | _rest] ->
      %Task{scratch_path: scratch} = Repo.get!(Task, run.task_id)

      assert prompt =~ "look at the app as it is in your browser first, then three options"
      assert prompt =~ "Call `browser_connect`: yours is named `plan`"
      assert prompt =~ "Running the app changes no code, so it is allowed"
      assert prompt =~ "with the driver's `shot(path)` under #{scratch}/design/reference/"
      assert prompt =~ "Each option is the real screen with the change in it, as faithful as a screenshot of the app"
      assert prompt =~ "No wireframes, lorem ipsum, placeholder boxes or grey bars"
      assert prompt =~ "open its screenshot beside the reference picture of the screen it changes"
      assert prompt =~ "If the browser cannot start, Rail fails the plan"
      refute prompt =~ "design from the code's templates"
      refute prompt =~ "support_read"
      {:ok, %OsProcess{task_id: run.task_id, run: run, task: run.task}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_plan_run(system_scope(), issue)
  end

  test "an issue made from a support conversation has Plan read it with support_read before writing", %{
    project: project,
    issue: issue
  } do
    conversation = support_conversation(project)
    issue = issue |> Ecto.Changeset.change(support_conversation_id: conversation.id) |> Repo.update!()

    expect(Tools, :start_os_process, fn %Run{} = run, ["-p", prompt | _rest] ->
      assert prompt =~
               "This issue was created from a customer's support conversation. Read it with `support_read` before " <>
                 "you write anything"

      refute prompt =~ "Two bugs."
      {:ok, %OsProcess{task_id: run.task_id, run: run, task: run.task}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_plan_run(system_scope(), issue)
  end

  test "a worktree that cannot be made leaves no task, no owner and broadcasts nothing", %{issue: %{id: issue_id} = issue} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")
    Phoenix.PubSub.subscribe(Rail.PubSub, "issues")
    test_pid = self()

    {:ok, starter} =
      Users.register_oauth_user(%{
        github_id: "gh_plan_starter",
        login: "plan-starter",
        email: "plan-starter@example.com"
      })

    # The worktree is made before the task is recorded, so its id is only known from the attempt. No transaction is
    # open while git fetches, so nothing is recorded or claimed yet in here.
    expect(Git, :get_or_create_worktree, fn _project, task ->
      send(test_pid, {:worktree_for, task.id})
      refute Repo.in_transaction?()
      refute Repo.exists?(from t in Task, where: t.issue_id == ^task.issue_id)
      assert %Issue{owner_user_id: nil} = Repo.get!(Issue, task.issue_id)

      {:error,
       "Failed to create worktree at #{task.worktree_path} (git worktree add exited 128): fatal: not a git repository"}
    end)

    assert {:error, {:worktree_failed, _reason}} = Pipeline.start_plan_run(Scope.for_user(starter), issue)

    assert_received {:worktree_for, task_id}
    refute_received {:pipeline_changed, ^task_id}
    refute_received {:issue_changed, ^issue_id}
    refute Repo.exists?(from t in Task, where: t.issue_id == ^issue.id)
    refute Repo.exists?(Run)
    assert %Issue{owner_user_id: nil} = Repo.reload!(issue)
    refute_enqueued(worker: AdvanceTrackerState)
    refute_enqueued(worker: SyncIssue)
  end

  # Plan reads and writes before it needs the app, so it starts at once and the setup joins the line behind it.
  test "a project with a worktree setup script starts the Plan agent at once, with the setup beside it", %{
    project: project,
    roles: %{plan: %Role{id: role_id}},
    issue: issue
  } do
    {:ok, _project} = Projects.update_project(system_scope(), project, %{worktree_setup_script: "bin/setup"})
    test_pid = self()

    expect(Tools, :start_os_process, fn %Run{role_id: ^role_id, task: %Task{worktree_slot: slot}} = run, _argv ->
      assert is_integer(slot)
      send(test_pid, :agent)
      {:ok, %OsProcess{kind: :agent, task_id: run.task_id, run: run, task: run.task}}
    end)

    expect(Tools, :start_command_process, fn %Run{role_id: ^role_id, task: %Task{worktree_slot: slot}} = run,
                                             :setup,
                                             "./bin/setup",
                                             _opts ->
      assert is_integer(slot)
      assert_received :agent
      {:ok, %OsProcess{kind: :setup, task_id: run.task_id, run: run}}
    end)

    assert {:ok, %OsProcess{kind: :agent, task_id: task_id}} = Pipeline.start_plan_run(system_scope(), issue)
    assert [%Run{role_id: ^role_id, status: :running}] = Repo.all(from r in Run, where: r.task_id == ^task_id)
    assert %Task{worktree_slot: slot} = Repo.get!(Task, task_id)
    assert is_integer(slot)
  end

  test "a setup script that cannot start fails the plan, whose agent keeps working", %{
    project: project,
    issue: issue
  } do
    {:ok, _project} = Projects.update_project(system_scope(), project, %{worktree_setup_script: "bin/setup"})

    expect(Tools, :start_os_process, fn run, _argv ->
      {:ok, %OsProcess{kind: :agent, task_id: run.task_id, run: run, task: run.task}}
    end)

    expect(Tools, :start_command_process, fn _run, :setup, _command, _opts -> {:error, :enoent} end)

    assert {:ok, %OsProcess{kind: :agent, task_id: task_id}} = Pipeline.start_plan_run(system_scope(), issue)

    assert [%Run{status: :running, error: "The worktree setup script could not start (:enoent)." <> rest}] =
             Repo.all(from r in Run, where: r.task_id == ^task_id)

    assert rest =~ "never from the code alone, so the plan failed"
  end

  test "an issue that already has its task and Plan run is refused, and nothing is spawned or resumed", %{
    roles: %{plan: role},
    issue: issue
  } do
    {:ok, task} = Pipeline.create_task(Repo.preload(issue, :project), :plan)

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    reject(&Tools.start_os_process/2)
    reject(Git, :get_or_create_worktree, 2)

    assert {:error, :task_exists} = Pipeline.start_plan_run(system_scope(), issue)

    assert Repo.reload!(run).started_at == run.started_at
    refute_enqueued(worker: AdvanceTrackerState)
  end

  test "a task another start records while git runs refuses this one, which records and spawns nothing", %{
    issue: issue
  } do
    {:ok, starter} =
      Users.register_oauth_user(%{github_id: "gh_plan_racer", login: "plan-racer", email: "plan-racer@example.com"})

    expect(Git, :get_or_create_worktree, fn _project, task ->
      {:ok, _theirs} = Pipeline.create_task(Repo.preload(issue, :project), :plan)
      {:ok, task.worktree_path}
    end)

    reject(&Tools.start_os_process/2)

    assert {:error, :task_exists} = Pipeline.start_plan_run(Scope.for_user(starter), issue)

    assert [_theirs] = Repo.all(from t in Task, where: t.issue_id == ^issue.id)
    refute Repo.exists?(Run)
    assert %Issue{owner_user_id: nil} = Repo.reload!(issue)
    refute_enqueued(worker: AdvanceTrackerState)
  end

  test "given a run it spawns that run, its brief carrying what is already saved", %{
    roles: %{plan: role},
    issue: issue
  } do
    {:ok, %Task{id: task_id} = task} = Pipeline.create_task(Repo.preload(issue, :project), :plan)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    worktree_path = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree_path, worktree_path <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{worktree_path: worktree_path})

    {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Attachments follow", description: "Body."})
    design = Path.join(task.scratch_path, "design")
    File.mkdir_p!(design)

    for key <- ["rows", "panel"] do
      File.write!(Path.join(design, "#{key}.html"), "<h1>#{key}</h1>")
      File.write!(Path.join(design, "#{key}.png"), "png")
      {:ok, _option} = Pipeline.save_design_option(task, %{key: key, title: String.capitalize(key), summary: "S."})
    end

    File.write!(Path.join(design, "picked"), "rows")
    {:ok, _plan} = Pipeline.save_plan(task, %{plan: @plan, design: "rows"})

    {:ok, %Run{id: run_id} = run} = Pipeline.start_or_resume_run(task, role, worktree_path)
    test_pid = self()

    # A retry, or a task back at Plan, starts on the default branch as it is now, in its sandbox.
    stub(Rail, :sandbox_runtime, fn -> :docker end)

    expect(Git, :fast_forward_branch, fn %Project{}, %Task{id: ^task_id} ->
      send(test_pid, :fast_forwarded)
      {:ok, :up_to_date}
    end)

    expect(Tools, :start_os_process, fn %Run{id: ^run_id} = spawned, ["-p", prompt | _rest] = argv ->
      assert_received :fast_forwarded
      assert prompt =~ "- The ticket: Attachments follow"
      assert prompt =~ "- Design options: Rows (rows), Panel (panel)"
      assert prompt =~ "- The human picked rows."
      assert prompt =~ "- The plan, written for rows."
      refute prompt =~ "save_split"
      refute "--agents" in argv
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_plan_run(%{run | role: role})
  end

  test "with Product and Design off, round 1 holds the issue as its ticket and the brief hands the issue over", %{
    issue: issue
  } do
    issue = issue |> Ecto.Changeset.change(skipped_steps: [:product, :design]) |> Repo.update!()

    expect(Tools, :start_os_process, fn %Run{} = run, ["-p", prompt | _rest] ->
      assert prompt =~ "- Product is off: the issue below is the ticket"
      assert prompt =~ "- Design is off: there are no design options"
      assert prompt =~ "1. The implementation plan, saved with `save_plan` as `plan`.\n2. Have the plan checked"
      refute prompt =~ "The design options:"
      {:ok, %OsProcess{task_id: run.task_id, run: run, task: run.task}}
    end)

    assert {:ok, %OsProcess{task_id: task_id}} = Pipeline.start_plan_run(system_scope(), issue)

    assert %Round{
             number: 1,
             plan: nil,
             approved_at: nil,
             ticket: %Round.Ticket{title: "Attachments follow their source document"}
           } = Pipeline.read_plan(Repo.get!(Task, task_id))
  end

  test "with Architect off the brief asks for no plan, and no round is started before the ticket", %{issue: issue} do
    issue = issue |> Ecto.Changeset.change(skipped_steps: [:architect]) |> Repo.update!()

    expect(Tools, :start_os_process, fn %Run{} = run, ["-p", prompt | _rest] ->
      assert prompt =~ "- Architect is off: there is no implementation plan."
      assert prompt =~ "- Approval needs the ticket and, when there are options, a pick."
      refute prompt =~ "Have the plan checked"
      {:ok, %OsProcess{task_id: run.task_id, run: run, task: run.task}}
    end)

    assert {:ok, %OsProcess{task_id: task_id}} = Pipeline.start_plan_run(system_scope(), issue)
    assert Pipeline.read_plan(Repo.get!(Task, task_id)) == nil
  end

  test "with Design, Architect and the demo off, approval needs the ticket alone", %{issue: issue} do
    issue = issue |> Ecto.Changeset.change(skipped_steps: [:design, :architect, :demo]) |> Repo.update!()

    expect(Tools, :start_os_process, fn %Run{} = run, ["-p", prompt | _rest] ->
      assert prompt =~ "- Approval needs the ticket.\n"
      assert prompt =~ "- The demo is off: Review records none, so never pass `record_demo`."
      {:ok, %OsProcess{task_id: run.task_id, run: run, task: run.task}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_plan_run(system_scope(), issue)
  end

  test "the brief carries the rules people set for Plan with the ids it cites them by, and not another role's", %{
    project: project,
    issue: issue
  } do
    stub_vertex(%{"source document" => vector([1.0])})

    %Learning{id: rule_id} =
      learning(project, %{rule: "Copy says task, never ticket", kind: :product, roles: [:plan]}, embedding: [1.0])

    learning(project, %{rule: "Engineers only", kind: :convention, roles: [:engineer]}, embedding: [1.0])

    expect(Tools, :start_os_process, fn %Run{} = run, ["-p", prompt | _rest] ->
      assert prompt =~ "- `#{rule_id}` Product: Copy says task, never ticket"
      refute prompt =~ "Engineers only"
      {:ok, %OsProcess{task_id: run.task_id, run: run, task: run.task}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_plan_run(system_scope(), issue)
  end

  test "a rule learned from a design comment on a large element carries no more than the start of its HTML", %{
    project: project,
    issue: issue
  } do
    stub_vertex(%{"source document" => vector([1.0])})
    html = "<section>" <> String.duplicate("a", 2_000) <> "NEVER_IN_A_BRIEF" <> "</section>"

    {:ok, [rule]} =
      Learnings.record_corrections(learnings_task(project, "SPR-9"), [
        %PlanComment{
          id: "pcm_spr_1",
          target: :design,
          option_key: "lanes",
          selector: "#lanes",
          element_text: "Lanes",
          element_tag: "section",
          body: "Fewer lanes",
          capture: %PlanCommentCapture{html: html, width: 1600, height: 900}
        }
      ])

    Repo.update_all(from(l in Learning, where: l.id == ^rule.id),
      set: [embedding: Pgvector.new(vector([1.0])), embedding_model: "gemini-embedding-001"]
    )

    expect(Tools, :start_os_process, fn %Run{} = run, ["-p", prompt | _rest] ->
      assert prompt =~ "Design (provisional, from a recent correction): Fewer lanes"
      assert prompt =~ String.slice(html, 0, 2_000)
      refute prompt =~ "NEVER_IN_A_BRIEF"
      {:ok, %OsProcess{task_id: run.task_id, run: run, task: run.task}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_plan_run(system_scope(), issue)
  end
end
