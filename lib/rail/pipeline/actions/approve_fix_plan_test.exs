defmodule Rail.Pipeline.Actions.ApproveFixPlanTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Workers.LinkTrackerUrl
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DocumentVersion
  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Workers.StartEngineer
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users

  @plan "Guard nil.\n\n### What changes\n\n#### `nil-crash`\n\nGuard it at the caller.\n\n" <>
          "### File-level changes\n\n#### `lib/a.ex`\n\nGuards nil. For `nil-crash`.\n\n```elixir sketch\ndef go, do: :ok\n```"

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :get_or_create_checkout, fn _project, task -> {:ok, task.checkout_path} end)
    stub(Git, :branch_fingerprint, fn _checkout_path -> %{head_sha: String.duplicate("a", 40), dirty_digest: "clean"} end)
    stub(Git, :base_status, fn _checkout_path, _base -> %{behind: false, conflicts: []} end)

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :review_lead)

    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Approve Fix Plan"})

    {:ok, task} = Pipeline.create_task(issue, :review)
    checkout_path = Path.join(System.tmp_dir!(), "rail_afp_wt_#{System.unique_integer([:positive])}")
    Enum.each([checkout_path, checkout_path <> ".git"], &File.mkdir_p!/1)
    on_exit(fn -> File.rm_rf(checkout_path) end)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: checkout_path})
    task = Repo.preload(task, :issue)
    Repo.insert!(%Round{task_id: task.id, number: 1, plan: "Filter by vendor.", approved_at: DateTime.utc_now()})
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        stage_outcome: :done,
        conversation_id: "sess_afp",
        started_at: DateTime.utc_now()
      })

    attrs = %{
      kind: :code,
      raised_by: :code_reviewer,
      problem: "It crashes.",
      file: "lib/a.ex",
      line: 3,
      fix: "Guard it.",
      why: "It crashes.",
      rule: "Every caller handles nil.",
      severity: :major,
      recommendation: :fix,
      places: [%{file: "lib/a.ex", line: 3}],
      evidence: [%{name: "range", kind: :code, file: "lib/a.ex", line: 3}]
    }

    {:ok, crash} = Pipeline.save_finding(task, Map.merge(attrs, %{key: "nil-crash", title: "Nil crashes the page"}))
    {:ok, nit} = Pipeline.save_finding(task, Map.merge(attrs, %{key: "a-nit", title: "A nit", severity: :nit}))
    {:ok, %{round: 1}} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), crash, :fix)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), nit, :skip)

    expect(Tools, :start_os_process, fn %Run{} = spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
    {:ok, _started} = Pipeline.start_fix_round(system_scope(), run)
    {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => @plan})
    {:ok, run} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})

    {:ok, %{id: ada_id} = ada} =
      Users.register_oauth_user(%{github_id: "gh_afp_ada", login: "ada-approve-fix-plan", email: "ada-afp@example.com"})

    %{
      task: task,
      run: run,
      crash: crash,
      nit: nit,
      ada: user_scope(user: %{ada | project_ids: [project.id]}),
      ada_id: ada_id
    }
  end

  test "approving the latest waiting plan makes it the next round and queues the engineer's start on it", %{
    task: %{id: task_id} = task,
    run: %{id: run_id} = run,
    ada: ada,
    ada_id: ada_id
  } do
    {:ok, _resaved} = Pipeline.save_fix_plan(task, %{"plan" => @plan, "record_demo" => true})
    {:ok, _marked} = Pipeline.update_task(task, %{marked_ready_at: DateTime.utc_now()})
    Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")
    reject(Tools, :start_os_process, 2)

    assert {:ok, %Run{id: ^run_id}} = Pipeline.approve_fix_plan(ada, run, 2)

    assert [
             %Round{number: 1},
             %Round{number: 2, plan: @plan, plan_version: 2, record_demo: true} = round
           ] =
             Pipeline.list_rounds(task)

    assert %Round{approved_at: %DateTime{}, approved_by_id: ^ada_id} = round
    assert %Task{stage: :engineer, marked_ready_at: nil} = Repo.reload!(task)
    assert %FixPlan{approved_by: "ada-approve-fix-plan", approved_at: %DateTime{}} = Pipeline.read_fix_plan(task)
    assert_enqueued(worker: StartEngineer, args: %{task_id: task_id})
    assert_received {:pipeline_changed, ^task_id}
  end

  test "a branch that conflicts with the default branch has the round merge it first, as the saved plan shows", %{
    task: %{id: task_id} = task,
    run: run,
    ada: ada
  } do
    stub(Git, :base_status, fn _checkout_path, "main" -> %{behind: true, conflicts: ["lib/a.ex"]} end)

    assert {:ok, %FixPlan{version: 2, base_conflicts: ["lib/a.ex"]} = saved} =
             Pipeline.save_fix_plan(task, %{"plan" => @plan})

    assert %{base_conflicts: ["lib/a.ex"]} = FixPlan.build_sheet(saved)
    assert %FixPlan{base_conflicts: ["lib/a.ex"]} = Pipeline.read_fix_plan(task)

    stub(Git, :base_status, fn _checkout_path, "main" -> %{behind: true, conflicts: ["lib/a.ex", "lib/b.ex"]} end)
    assert {:ok, %Run{}} = Pipeline.approve_fix_plan(ada, run, 2)

    assert [%Round{number: 1}, %Round{number: 2, plan: plan}] = Pipeline.list_rounds(task)

    assert plan =~ ~r/\A### Merge `main` first\n\nThe branch conflicts with `origin\/main` in 2 files, so/
    refute plan =~ "lib/b.ex"

    assert String.ends_with?(plan, "\n\n" <> @plan)
    assert %FixPlan{base_conflicts: ["lib/a.ex", "lib/b.ex"]} = Pipeline.read_fix_plan(task)
    assert %Task{id: ^task_id, base_conflicts: ["lib/a.ex", "lib/b.ex"]} = Repo.reload!(task)
  end

  test "a branch the default branch merges into cleanly keeps the plan as it was saved", %{
    task: task,
    run: run,
    ada: ada
  } do
    stub(Git, :base_status, fn _checkout_path, "main" -> %{behind: true, conflicts: []} end)

    assert {:ok, %Run{}} = Pipeline.approve_fix_plan(ada, run, 1)
    assert [%Round{number: 1}, %Round{number: 2, plan: @plan}] = Pipeline.list_rounds(task)
  end

  test "a plan that changes the ticket puts it on the new round and the issue once approved", %{
    task: task,
    run: run,
    ada: ada
  } do
    {:ok, _designed} =
      Issues.update_issue(task.issue, %{description: "Filter by vendor.\n\n## Design: Chips\n\nChips."})

    amended = "### Changes to the plan\n\n- Criteria: vendor becomes tag, as Ada asked.\n\n" <> @plan

    {:ok, _saved} =
      Pipeline.save_fix_plan(task, %{"plan" => amended, "title" => "Filter by tag", "description" => "Filter by tag."})

    reject(Tools, :start_os_process, 2)
    assert {:ok, %Run{}} = Pipeline.approve_fix_plan(ada, run, 2)

    assert %Round{number: 2, ticket: %Round.Ticket{title: "Filter by tag", description: "Filter by tag."}} =
             Pipeline.read_plan(task)

    assert %{title: "Filter by tag", description: "Filter by tag.\n\n## Design: Chips\n\nChips."} =
             Repo.reload!(task.issue)
  end

  test "a plan that changes the ticket adds a version of it once approved, and one that leaves the ticket adds none", %{
    task: %{id: task_id} = task,
    run: run,
    ada: ada
  } do
    {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => @plan})
    reject(Tools, :start_os_process, 2)
    assert {:ok, %Run{}} = Pipeline.approve_fix_plan(ada, run, 2)
    assert [] = Repo.all(from v in DocumentVersion, where: v.task_id == ^task_id and v.target == :ticket)

    amended = "### Changes to the plan\n\n- Criteria: vendor becomes tag, as Ada asked.\n\n" <> @plan
    {:ok, _review} = Pipeline.update_task(task, %{stage: :review})
    put_fix_plan(task, %{round: 2, findings: [%{key: "nil-crash", title: "Nil crashes the page"}]})
    {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => amended, "title" => "Filter by tag"})
    assert {:ok, %Run{}} = Pipeline.approve_fix_plan(ada, run, 1)

    assert [%DocumentVersion{target: :ticket, fields: %{"title" => "Filter by tag", "description" => nil}}] =
             Repo.all(from v in DocumentVersion, where: v.task_id == ^task_id and v.target == :ticket)
  end

  test "a ticket with no design section takes the new description as it is", %{task: task, run: run, ada: ada} do
    amended = "### Changes to the plan\n\n- Criteria: vendor becomes tag, as Ada asked.\n\n" <> @plan
    {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => amended, "description" => "Filter by tag."})
    reject(Tools, :start_os_process, 2)

    assert {:ok, %Run{}} = Pipeline.approve_fix_plan(ada, run, 2)
    assert %{description: "Filter by tag."} = Repo.reload!(task.issue)
  end

  test "a plan that changed the design swaps the issue's old design section for one linking the page", %{
    task: %{issue_id: issue_id} = task,
    run: run,
    ada: ada
  } do
    put_design(task, [%{key: "chips", title: "Chips", summary: "As a menu now."}], picked: "chips")

    {:ok, _old} =
      Issues.update_issue(task.issue, %{
        description: "Filter by vendor.\n\n## Design: Chips\n\nChips.\n\n![Chips](old.png)"
      })

    amended = "### Changes to the plan\n\n- Design: chips become a menu, as Ada asked.\n\n" <> @plan
    {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => amended, "design_changed" => true})
    reject(&Issues.upload_asset/4)
    reject(Tools, :start_os_process, 2)

    assert {:ok, %Run{}} = Pipeline.approve_fix_plan(ada, run, 2)

    url = "#{RailWeb.Endpoint.url()}/tasks/#{task.id}/design/chips"
    description = "Filter by vendor.\n\n## Design: Chips\n\nAs a menu now.\n\n[Open the design](#{url})"
    assert %Issue{description: ^description} = Repo.get!(Issue, issue_id)
    assert_enqueued(worker: LinkTrackerUrl, args: %{issue_id: issue_id, url: url, title: "Design: Chips"})
  end

  test "a design changed with nothing picked puts no design section up", %{task: task, run: run, ada: ada} do
    {:ok, _old} = Issues.update_issue(task.issue, %{description: "Filter."})
    amended = "### Changes to the plan\n\n- Design: a menu, as Ada asked.\n\n" <> @plan
    {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => amended, "design_changed" => true})
    reject(Tools, :start_os_process, 2)

    assert {:ok, %Run{}} = Pipeline.approve_fix_plan(ada, run, 2)
    assert %{description: "Filter."} = Repo.reload!(task.issue)
    refute_enqueued(worker: LinkTrackerUrl)
  end

  test "a replaced version, or a plan revising, is refused and nothing starts", %{
    task: task,
    run: run,
    ada: ada
  } do
    {:ok, %FixPlan{saved_at: saved_at}} = Pipeline.save_fix_plan(task, %{"plan" => @plan <> " Again."})
    reject(Tools, :start_os_process, 2)

    assert {:error, {:fix_plan_replaced, ^saved_at}} = Pipeline.approve_fix_plan(ada, run, 1)

    task
    |> Pipeline.read_fix_plan()
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_embed(:comments, [%FixPlan.Comment{number: 1, kind: :diff, text: "Why?"}])
    |> Repo.update!()

    assert {:error, {:fix_plan_not_waiting, :revising}} = Pipeline.approve_fix_plan(ada, run, 2)
    assert %FixPlan{approved_at: nil} = Pipeline.read_fix_plan(task)
    assert %Run{status: :finished} = Repo.reload!(run)
  end

  test "a plan whose rulings changed after it was saved is refused, and approved once they are changed back", %{
    run: run,
    crash: crash,
    ada: ada
  } do
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), crash, :skip)
    assert {:error, {:fix_plan_not_waiting, :outdated}} = Pipeline.approve_fix_plan(ada, run, 1)
    assert %Run{status: :finished} = Repo.reload!(run)

    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), crash, :fix)
    assert {:ok, %Run{}} = Pipeline.approve_fix_plan(ada, run, 1)
  end

  test "two Approves of the latest plan at once make one round and queue the engineer's start once", %{
    task: task,
    run: run,
    ada: ada
  } do
    results =
      Elixir.Task.await_many(for _tab <- 1..2, do: Elixir.Task.async(fn -> Pipeline.approve_fix_plan(ada, run, 1) end))

    assert [{:error, {:fix_plan_not_waiting, :approved}}, {:ok, %Run{}}] = Enum.sort(results)
    assert [%Round{number: 1}, %Round{number: 2}] = Pipeline.list_rounds(task)
    assert [%Oban.Job{}] = all_enqueued(worker: StartEngineer)
  end

  test "an Approve while the review agent works, with a question open, or with no plan saved, is refused", %{
    task: task,
    run: run,
    ada: ada
  } do
    reject(Tools, :start_os_process, 2)
    {:ok, working} = Pipeline.update_run(run, %{status: :running})
    assert {:error, :stage_running} = Pipeline.approve_fix_plan(ada, working, 1)

    {:ok, idle} = Pipeline.update_run(working, %{status: :finished})

    question = Repo.insert!(%Question{task_id: task.id, run_id: run.id, prompt: "Which cache?"})
    assert {:error, {:unanswered_questions, 1}} = Pipeline.approve_fix_plan(ada, idle, 1)
    Repo.update!(Question.changeset(question, %{status: :dismissed}))
    fix_plan = Pipeline.read_fix_plan(task)
    fix_plan |> Ecto.Changeset.change(plan: nil, version: 0) |> Repo.update!()

    assert {:error, {:fix_plan_not_waiting, :writing}} = Pipeline.approve_fix_plan(ada, idle, 0)

    Repo.delete!(fix_plan)
    assert {:error, :no_fix_plan} = Pipeline.approve_fix_plan(ada, idle, 0)
  end

  test "approving drops the other readers' unsent comments on the plan, keeps the sent and the other documents' and tells their authors",
       %{task: %{id: task_id} = task, run: run, ada: ada, ada_id: ada_id} do
    {:ok, %{id: grace_id}} =
      Users.register_oauth_user(%{
        github_id: "gh_afp_grace",
        login: "grace-approve-fix-plan",
        email: "grace-afp@example.com"
      })

    line = %PlanComment{
      task_id: task_id,
      element_kind: :paragraph,
      element_label: "Fix finding nil-crash, paragraph 1",
      element_occurrence: 1,
      element_text: "Guard it at the caller.",
      body: "Hm."
    }

    Repo.insert!(%{line | user_id: grace_id, target: :fix_plan, body: "Grace's unsent."})
    %{id: sent_id} = Repo.insert!(%{line | user_id: ada_id, target: :fix_plan, status: :sent, body: "Sent."})
    %{id: queued_id} = Repo.insert!(%{line | user_id: grace_id, target: :fix_plan, status: :queued, body: "Queued."})
    %{id: plan_id} = Repo.insert!(%{line | user_id: ada_id, target: :plan, body: "On the first plan."})

    Phoenix.PubSub.subscribe(Rail.PubSub, "plan_comments:#{task_id}:#{ada_id}")
    Phoenix.PubSub.subscribe(Rail.PubSub, "plan_comments:#{task_id}:#{grace_id}")
    reject(Tools, :start_os_process, 2)

    assert {:ok, %Run{}} = Pipeline.approve_fix_plan(ada, run, 1)

    assert [^plan_id, ^queued_id, ^sent_id] =
             Repo.all(from c in PlanComment, where: c.task_id == ^task_id, order_by: c.body, select: c.id)

    assert_received {:plan_comments_changed, ^task_id}
    refute_received {:plan_comments_changed, ^task_id}
    assert %FixPlan{approved_at: %DateTime{}} = Pipeline.read_fix_plan(task)
  end

  test "an Approve waits on the approver's unsent comments, an unruled finding and an unfiled new issue", %{
    task: %{id: task_id} = task,
    run: run,
    nit: nit,
    ada: ada,
    ada_id: ada_id
  } do
    reject(Tools, :start_os_process, 2)

    plan_comment =
      Repo.insert!(%PlanComment{
        task_id: task_id,
        user_id: ada_id,
        target: :fix_plan,
        element_kind: :file,
        element_label: "File 1",
        element_occurrence: 1,
        element_text: "lib/a.ex",
        body: "Not this file."
      })

    {:ok, diff_comment} =
      Pipeline.create_diff_comment(ada, task, %{
        path: "lib/a.ex",
        line_kind: :added,
        line: 3,
        line_text: "x = 1",
        filter: :branch,
        body: "Rename it."
      })

    assert {:error, {:unsent_comments, 2}} = Pipeline.approve_fix_plan(ada, run, 1)
    Repo.delete!(plan_comment)
    assert {:error, {:unsent_comments, 1}} = Pipeline.approve_fix_plan(ada, run, 1)
    Repo.delete!(diff_comment)

    nit = nit |> Repo.reload!() |> Ecto.Changeset.change(decision: nil, recommendation: :skip) |> Repo.update!()
    assert {:error, {:undecided_findings, 1}} = Pipeline.approve_fix_plan(ada, run, 1)

    nit |> Ecto.Changeset.change(decision: :new_issue) |> Repo.update!()
    assert {:error, {:unfiled_issues, 1}} = Pipeline.approve_fix_plan(ada, run, 1)

    assert %FixPlan{approved_at: nil} = Pipeline.read_fix_plan(task)
    assert [%Round{number: 1}] = Pipeline.list_rounds(task)
  end

  test "a refused Approve leaves the unsent comments on the plan", %{
    task: %{id: task_id},
    run: run,
    ada: ada,
    ada_id: ada_id
  } do
    Repo.insert!(%PlanComment{
      task_id: task_id,
      user_id: ada_id,
      target: :fix_plan,
      element_kind: :file,
      element_label: "File 1",
      element_occurrence: 1,
      element_text: "lib/a.ex",
      body: "Not this file."
    })

    reject(Tools, :start_os_process, 2)

    assert {:error, {:fix_plan_replaced, _saved_at}} = Pipeline.approve_fix_plan(ada, run, 0)

    assert [%PlanComment{status: :unsent, body: "Not this file."}] =
             Repo.all(from c in PlanComment, where: c.task_id == ^task_id)
  end

  test "a scope outside the task's project reads it as not found", %{run: run} do
    assert {:error, :not_found} = Pipeline.approve_fix_plan(user_scope(), run, 1)
  end
end
