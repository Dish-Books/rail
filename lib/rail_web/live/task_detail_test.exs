defmodule RailWeb.Live.TaskDetailTest do
  use RailWeb.ConnCase, async: true
  use Oban.Testing, repo: Rail.Repo

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Rail.Git.Utils.ParseDiff

  alias Rail.Git
  alias Rail.Issues.Schemas.Issue
  alias Rail.Learnings
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.DemoBeat
  alias Rail.Pipeline.Schemas.DocumentVersion
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.FixPlan
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Workers.StartEngineer
  alias Rail.Projects
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Storage.Clients.ObjectStorage
  alias Rail.Tools
  alias Rail.Tools.Schemas.BrowserSession
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users

  @clock RailWeb.Utils.MonotonicMs

  setup %{conn: conn, project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :list_default_branch_paths, fn _project, paths -> if paths == [], do: MapSet.new() end)

    id = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "rst-1-#{id}",
        login: "dana-#{id}",
        name: "Dana",
        email: "dana-#{id}@rst.example"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})
    {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)
    {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
    task = learnings_task(project, "RST-1", :review)

    checkout = Path.join(task.scratch_path, "checkout")
    Enum.each([checkout, checkout <> ".git"], &File.mkdir_p!/1)
    head = Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)
    File.write!(Path.join(checkout, "HEAD"), head)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: checkout})

    stub(Git, :branch_fingerprint, fn %{checkout_path: checkout_path} ->
      case File.read(Path.join(checkout_path, "HEAD")) do
        {:ok, head} -> %{head_sha: head, dirty_digest: "clean"}
        {:error, _gone} -> nil
      end
    end)

    stub(Git, :load_branch_history, fn _task, _rounds ->
      %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
    end)

    load_diff = fn scope, task, filter, _previous ->
      if Task.checkout_present?(task) do
        viewed = Git.list_viewed_files(scope, task, :diff)

        name =
          case filter do
            {:commit, sha} -> "#{sha}.diff"
            _branch -> "branch.diff"
          end

        patch =
          case File.read(Path.join(task.checkout_path, name)) do
            {:ok, patch} -> patch
            {:error, :enoent} -> ""
          end

        {:ok,
         for file <- parse_diff(patch) do
           rows = Enum.map(file.rows, &Map.put(&1, :html, nil))
           Map.merge(file, %{rows: rows, viewed?: viewed[file.path] == file.digest})
         end}
      else
        {:error, :no_checkout}
      end
    end

    stub(Git, :load_diff, load_diff)
    stub(Git, :load_diff, fn scope, task, filter -> load_diff.(scope, task, filter, []) end)
    stub(Git, :checkout_dirty?, fn _checkout_path -> false end)

    {:ok, engineer_run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: engineer.id,
        status: :finished,
        stage_outcome: :done,
        conversation_id: "sess_rst_engineer",
        started_at: DateTime.utc_now()
      })

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: lead.id,
        status: :finished,
        stage_outcome: :done,
        conversation_id: "sess_rst_lead",
        started_at: DateTime.utc_now()
      })

    code = %{
      kind: :code,
      raised_by: :code_reviewer,
      title: "A view-only member can send diff comments",
      problem: "The event never checks the member's role.",
      file: "lib/rail_web/live/engineer_stage.ex",
      line: 365,
      end_line: 381,
      fix: "Check the role inside the action.",
      why: "The hidden button is the only check.",
      rule: "Only a member who can edit the task can send its comments.",
      severity: :blocker,
      recommendation: :fix,
      places: [
        %{file: "lib/rail_web/live/engineer_stage.ex", line: 365, label: "handle_event(\"send_diff_comments\")"},
        %{file: "lib/rail/pipeline/actions/send_diff_comments.ex", line: 22, label: "send_diff_comments/2"}
      ],
      evidence: [%{name: "The handler", kind: :code, file: "lib/rail_web/live/engineer_stage.ex", line: 365}]
    }

    screen = %{
      kind: :screen,
      raised_by: :explorer,
      title: "Send stays enabled while a round is on its way",
      problem: "A second click sends the same comments twice.",
      screen: "Engineer tab, Diff toolbar",
      steps: ["Comment on 2 lines", "Click Send", "Click it again"],
      fix: "Disable Send until the server answers.",
      why: "Two runs for one round.",
      rule: "A round is sent once, however many times Send is pressed.",
      severity: :major,
      recommendation: :fix,
      places: [%{screen: "Engineer tab, Diff toolbar", label: "Send button"}],
      evidence: [%{name: "deliveries", kind: :log, text: "2 deliveries for one round"}]
    }

    %{
      conn: log_in_user(conn, user),
      user: user,
      task: task,
      run: run,
      engineer_run: engineer_run,
      head: head,
      code: code,
      screen: screen
    }
  end

  test "the rail shows the task's items, then Findings, Diff, Screens, Demo and Browser, each with its state as its title",
       %{
         conn: conn,
         task: task,
         code: code,
         screen: screen
       } do
    {:ok, _code} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _screen} = Pipeline.save_finding(task, Map.put(screen, :key, "send-twice"))
    {:ok, _pass} = Pipeline.save_review(task)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#review-items #review-item-findings[aria-current=true][title='Findings: 2 to rule']")
    assert has_element?(view, "#review-item-findings [data-qa=review_item_badge]", "2")
    assert has_element?(view, "#review-item-diff[title='Diff: No commits yet']")
    assert has_element?(view, "#review-item-screens[title='Screens: No screens yet']")
    assert has_element?(view, "#review-item-demo[title='Demo: None recorded']")
    assert has_element?(view, "#review-item-browser[title='Browser: No browsers open']")

    assert ["issue", "plan", "comments", "findings", "diff", "screens", "demo", "browser"] =
             view
             |> render()
             |> Floki.parse_document!()
             |> Floki.find("#review-items button")
             |> Enum.flat_map(&Floki.attribute(&1, "phx-value-item"))

    assert has_element?(view, "#review-item-findings .sr-only", "2 to rule")
  end

  test "the list groups findings by round, newest first, with a Fix finding still failing carried into the round", %{
    conn: conn,
    task: %{checkout_path: checkout} = task,
    code: code,
    screen: screen
  } do
    {:ok, carried} = Pipeline.save_finding(task, Map.put(screen, :key, "send-twice"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), carried, :fix)
    File.write!(Path.join(checkout, "HEAD"), Base.encode16(:crypto.strong_rand_bytes(20), case: :lower))

    {:ok, _fixed} =
      Pipeline.save_finding(task, %{
        key: "send-twice",
        status: "fixed",
        covered: [1],
        test: %{file: "test/send_test.exs", name: "sends once"}
      })

    {:ok, _pass} = Pipeline.save_review(task)
    File.write!(Path.join(checkout, "HEAD"), Base.encode16(:crypto.strong_rand_bytes(20), case: :lower))
    {:ok, _new} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, %Finding{carried_round: 3}} = Pipeline.save_finding(task, %{key: "send-twice", status: "not_fixed"})
    {:ok, _pass} = Pipeline.save_review(task)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert ["Round 3", "Carried into round 3"] =
             view
             |> render()
             |> Floki.parse_document!()
             |> Floki.find("#review-finding-list [data-qa=review_finding_group] > p")
             |> Enum.map(&String.trim(Floki.text(&1)))

    assert has_element?(view, "#finding-send-twice [data-qa=review_finding_state]", "Fix · still failing on")
    assert has_element?(view, "#finding-view-only-send [data-qa=review_finding_state]", "Needs your call")
  end

  test "Send waits until every finding is ruled, then carries those ruled Fix; ruling moves on to the next", %{
    conn: conn,
    task: task,
    run: run,
    code: code,
    screen: screen
  } do
    stub(@clock, :monotonic_ms, fn -> 0 end)

    {:ok, _code} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _screen} = Pipeline.save_finding(task, Map.put(screen, :key, "send-twice"))
    {:ok, _pass} = Pipeline.save_review(task)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#review-finding-footer", "2 to rule")
    refute has_element?(view, "#review-finding-footer button")
    assert has_element?(view, "#send-review-tray[disabled]")
    assert has_element?(view, "#review-send-tray-hint", "Rule every finding before you send: 2 still need a ruling.")

    view |> element("#decide-fix-view-only-send") |> render_click()
    assert has_element?(view, "#finding-send-twice[aria-current=true]")
    assert %Finding{decision: :fix} = Repo.get_by!(Finding, task_id: task.id, key: "view-only-send")
    assert has_element?(view, "#send-review-tray[disabled]")

    stub(@clock, :monotonic_ms, fn -> 1_000 end)
    view |> element("#decide-skip-send-twice") |> render_click()
    assert has_element?(view, "#review-finding-footer", "1 to fix · 1 not fixing")
    view |> element("#review-send-tray-fold") |> render_click()
    assert has_element?(view, "#review-tray-finding-view-only-send", "A view-only member can send diff comments")
    refute has_element?(view, "#review-tray-finding-send-twice")
    refute has_element?(view, "#send-review-tray[disabled]")

    expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: %{spawned | status: :running}}} end)
    view |> element("#send-review-tray", "Send 1") |> render_click()

    assert %{stage_outcome: :in_progress} = Repo.reload!(run)
  end

  test "at Finalize and after the merge a comment waits in the tray with Send, which resumes the lead, never Finish review",
       %{conn: conn, user: user, task: task, run: %{id: run_id} = run, code: code} do
    {:ok, _finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, finalizing} = Pipeline.update_task(task, %{stage: :finalize, pr_number: 31})
    diff = %{path: "lib/a.ex", line_kind: :added, line: 3, line_text: "x = 1", filter: :branch}
    {:ok, _comment} = Pipeline.create_diff_comment(user_scope(user: user), task, Map.put(diff, :body, "Name it."))

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    _settled = render(view)
    assert has_element?(view, "#send-review-tray", "Send 1")
    refute has_element?(view, "#send-review-tray[disabled]")
    refute has_element?(view, "#finish-review")
    refute has_element?(view, "#decide-fix-view-only-send")

    expect(Tools, :start_os_process, fn %{id: ^run_id} = spawned, ["-p", prompt | _rest] ->
      assert prompt =~ "on the human's 1 comment."
      {:ok, %OsProcess{run: spawned}}
    end)

    view |> element("#send-review-tray", "Send 1") |> render_click()
    assert %{stage: :finalize} = Repo.reload!(task)

    {:ok, _idle} = Pipeline.update_run(Repo.reload!(run), %{status: :finished})
    {:ok, merged} = Pipeline.update_task(finalizing, %{stage: :merged, merged_at: DateTime.utc_now()})
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    _settled = render(view)
    refute has_element?(view, "#review-send-tray")

    {:ok, _again} = Pipeline.create_diff_comment(user_scope(user: user), task, Map.put(diff, :body, "And this."))
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    _settled = render(view)
    assert has_element?(view, "#send-review-tray", "Send 1")

    {:ok, _cleaned} = Pipeline.update_task(merged, %{cleaned_up_at: DateTime.utc_now()})
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    _settled = render(view)
    refute has_element?(view, "#review-send-tray")
  end

  test "the tray reads Finish review when every finding is ruled Don't fix, and it and the rulings are gone once finished",
       %{conn: conn, task: task, code: code} do
    {:ok, finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), finding, :skip)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    _settled = render(view)
    assert has_element?(view, "#review-send-tray", "Nothing to send")
    assert has_element?(view, "#review-send-tray-hint", "Nothing to fix. Finish review closes the review.")
    assert has_element?(view, "#decide-fix-view-only-send")

    view |> element("#finish-review") |> render_click()
    _settled = render(view)

    assert %{stage: :finalize} = Repo.reload!(task)
    refute has_element?(view, "#finish-review")

    refute has_element?(view, "#review-send-tray")
    refute has_element?(view, "#decide-fix-view-only-send")
    refute has_element?(view, "#decide-skip-view-only-send")
    assert has_element?(view, "#review-status[data-phase=finished]", "Nothing left to rule")
    assert has_element?(view, "#review-item-findings [data-qa=review_item_done]")
    assert has_element?(view, "#task-status-chip", "Ready to finalize")
  end

  test "Finish review after a failed chat turn reads finished on the header", %{
    conn: conn,
    task: task,
    run: run,
    code: code
  } do
    {:ok, finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), finding, :skip)
    {:ok, _failed} = Pipeline.update_run(run, %{stage_outcome: :in_progress, error: "The turn failed."})

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    assert has_element?(view, "#task-status-chip", "Review failed")

    view |> element("#finish-review") |> render_click()
    _settled = render(view)

    assert has_element?(view, "#task-status-chip", "Ready to finalize")
    refute has_element?(view, "#task-status-chip", "Review failed")
  end

  test "a finding reads whole: Problem, Where, Fix, Why, its evidence, the rule with every place, its commits and history",
       %{conn: conn, user: user, task: task, head: head, code: code, screen: screen} do
    {:ok, finding} = Pipeline.save_finding(task, Map.merge(code, %{key: "view-only-send", note: "From the diff."}))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(user_scope(user: user), finding, :fix)
    {:ok, _screen} = Pipeline.save_finding(task, Map.put(screen, :key, "send-twice"))
    short = String.slice(head, 0, 7)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#finding-view-only-send") |> render_click()

    assert has_element?(view, "#review-finding-detail [data-qa=finding_round]", "Round 1")
    assert has_element?(view, "[data-qa=finding_problem]", "The event never checks the member's role.")
    assert has_element?(view, "[data-qa=finding_where]", "lib/rail_web/live/engineer_stage.ex:365-381")
    assert has_element?(view, "[data-qa=finding_fix]", "Check the role inside the action.")
    assert has_element?(view, "[data-qa=finding_why]", "Why fix")
    assert has_element?(view, "[data-qa=finding_recommendation]", "Code reviewer recommends Fix")
    assert has_element?(view, "#finding-rule", "Only a member who can edit the task can send its comments.")
    assert has_element?(view, "#finding-places", "Applies in 2 places")
    assert has_element?(view, "#finding-places [data-qa=finding_place]", "send_diff_comments/2")
    assert has_element?(view, "[data-qa=finding_raised_in]", short)
    refute has_element?(view, "[data-qa=finding_fixed_in]")
    assert has_element?(view, "[data-qa=finding_note]", "Raised on #{short}, from code reviewer: From the diff.")
    assert has_element?(view, "[data-qa=finding_note]", "You ruled Fix")

    view |> element("#finding-send-twice") |> render_click()
    assert has_element?(view, "[data-qa=finding_where] ol li", "Click it again")
    assert has_element?(view, "#finding-evidence [data-qa=finding_evidence_taken]", "Taken on #{short}")
    assert has_element?(view, "#finding-evidence [data-qa=finding_evidence_text]", "2 deliveries for one round")
    assert has_element?(view, "[data-qa=finding_recommendation]", "QA explorer recommends Fix")
  end

  test "a comment written on a piece of a finding shows under it and in the tray, and leaves both once sent", %{
    conn: conn,
    task: task,
    run: run,
    code: code
  } do
    {:ok, finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), finding, :skip)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#finding-place-2 > [data-qa=finding_comment_add]") |> render_click()
    view |> form("#finding-comment-form", %{"body" => "   "}) |> render_submit()
    assert has_element?(view, "#finding-place-2 #finding-comment-form")

    view |> form("#finding-comment-form", %{"body" => "It is the caller too."}) |> render_change()
    view |> form("#finding-comment-form", %{"body" => "It is the caller too."}) |> render_submit()

    refute has_element?(view, "#finding-comment-form")

    assert has_element?(
             view,
             "#finding-place-2 [data-qa=document_comment]",
             "It is the caller too."
           )

    view |> element("#review-send-tray-fold") |> render_click()
    assert has_element?(view, "#review-send-tray [data-kind=finding]", "Place 2, send_diff_comments/2")
    assert has_element?(view, "#review-send-tray [data-kind=finding]", "It is the caller too.")
    assert has_element?(view, "#send-review-tray", "Send 1")

    expect(Tools, :start_os_process, fn spawned, ["-p", prompt | _rest] ->
      assert prompt =~ "lib/rail/pipeline/actions/send_diff_comments.ex:22"
      assert prompt =~ "It is the caller too."
      {:ok, %OsProcess{run: %{spawned | status: :running}}}
    end)

    view |> element("#send-review-tray", "Send 1") |> render_click()
    _settled = render(view)

    refute has_element?(view, "#review-finding-detail [data-qa=document_comment]")
    refute has_element?(view, "#review-send-tray [data-kind=finding]")
    assert %{stage_outcome: :in_progress} = Repo.reload!(run)
  end

  test "a finding comment's box cancels, closes on another finding, Edit changes a comment and Remove takes it out", %{
    conn: conn,
    user: user,
    task: task,
    code: code,
    screen: screen
  } do
    {:ok, finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _other} = Pipeline.save_finding(task, Map.put(screen, :key, "send-twice"))
    {:ok, _pass} = Pipeline.save_review(task)

    {:ok, _comment} =
      Pipeline.create_finding_comment(user_scope(user: user), task, %{
        "finding_id" => finding.id,
        "piece" => "title",
        "body" => "Say who."
      })

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#finding-view-only-send") |> render_click()
    assert has_element?(view, "[data-qa=finding_title_comments] [data-qa=document_comment]", "Say who.")

    view |> element("[data-qa=finding_rule_text] [data-qa=finding_comment_add]") |> render_click()
    view |> element("#finding-comment-form [data-qa=finding_comment_cancel]") |> render_click()
    refute has_element?(view, "#finding-comment-form")

    for params <- [%{"piece" => "place", "index" => "7"}, %{"piece" => "verdict"}] do
      view |> with_target("#task-detail") |> render_click("open_finding_comment", params)
      refute has_element?(view, "#finding-comment-form")
    end

    view |> element("[data-qa=finding_rule_text] [data-qa=finding_comment_add]") |> render_click()
    view |> element("#finding-send-twice") |> render_click()
    refute has_element?(view, "#finding-comment-form")
    refute has_element?(view, "[data-qa=finding_title_comments] [data-qa=document_comment]")

    view |> element("#finding-view-only-send") |> render_click()
    title = "[data-qa=finding_title_comments] [data-qa=document_comment]"
    view |> element("#{title} [data-qa=comment_edit]") |> render_click()
    view |> form("#{title} [data-qa=comment_edit_form]", %{"body" => "Say who wrote it."}) |> render_submit()
    _settled = render(view)
    assert has_element?(view, title, "Say who wrote it.")
    view |> element("[data-qa=finding_title_comments] [data-qa=document_comment_remove]") |> render_click()
    refute has_element?(view, "[data-qa=finding_title_comments] [data-qa=document_comment]")
    refute has_element?(view, "#review-send-tray [data-kind=finding]")

    view |> with_target("#task-detail") |> render_click("remove_finding_comment", %{"id" => "fcm_gone"})
    view |> with_target("#task-detail") |> render_click("save_finding_comment", %{"body" => "No box."})
    view |> with_target("#task-detail") |> render_click("change_finding_comment", %{"body" => "No box."})
    assert Pipeline.list_finding_comments(user_scope(user: user), task) == []
  end

  test "a finding comment takes pictures and is saved with pictures alone, shown under its piece", %{
    conn: conn,
    task: task,
    code: code
  } do
    bucket = stub_bucket()
    {:ok, _finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#finding-place-2 > [data-qa=finding_comment_add]") |> render_click()

    view
    |> file_input("#finding-comment-form", :comment_images, [%{name: "place.png", content: "PNG", type: "image/png"}])
    |> render_upload("place.png")

    assert has_element?(view, "[data-qa=finding_comment_attachments] [title='place.png']")
    view |> form("#finding-comment-form", %{"body" => " "}) |> render_submit()

    refute has_element?(view, "#finding-comment-form")
    assert [%{body: "", images: [file]}] = Repo.all(Rail.Pipeline.Schemas.FindingComment)
    assert bucket_objects(bucket)["tasks/#{task.id}/attachments/#{file}"] == {"image/png", "PNG"}
    assert has_element?(view, "#finding-place-2 img[src='/tasks/#{task.id}/attachments/#{file}']")
  end

  test "a finding comment a task that moved on refuses says why, and closes the box, as a refused ruling says why", %{
    conn: conn,
    task: task,
    code: code
  } do
    {:ok, _finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    for {reason, said} <- [
          cleaned_up: "This task is cleaned up, so it takes no more comments.",
          not_found: "That finding has no such piece to comment on."
        ] do
      view |> element("[data-qa=finding_fix] [data-qa=finding_comment_add]") |> render_click()
      expect(Pipeline, :create_finding_comment, fn _scope, _task, _attrs, _images -> {:error, reason} end)
      view |> form("#finding-comment-form", %{"body" => "Fold it."}) |> render_submit()

      assert has_element?(view, "#review-error", said)
      refute has_element?(view, "#finding-comment-form")
    end

    expect(Pipeline, :decide_finding, fn _scope, _finding, :fix -> {:error, :review_finished} end)
    view |> element("#decide-fix-view-only-send") |> render_click()

    assert has_element?(view, "#review-error", "The review is finished, so its rulings are settled.")

    expect(Pipeline, :decide_finding, fn _scope, _finding, :new_issue -> {:error, :issue_filed} end)
    view |> element("#decide-new_issue-view-only-send") |> render_click()

    assert has_element?(
             view,
             "#review-error",
             "That finding is filed as a new issue, so its ruling can no longer change."
           )

    for {reason, said} <- [
          finding_fixed: "That finding is fixed, so its ruling can no longer change.",
          suppressed: "A rule already leaves that finding alone, so the only ruling it takes is Fix."
        ] do
      expect(Pipeline, :decide_finding, fn _scope, _finding, :skip -> {:error, reason} end)
      view |> element("#decide-skip-view-only-send") |> render_click()

      assert has_element?(view, "#review-error", said)
    end
  end

  test "ruling New issue shows the issue Send files, in the list and the tray, and a Send elsewhere shows it filed", %{
    conn: conn,
    task: task,
    run: run,
    code: code,
    screen: screen
  } do
    {:ok, code_finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _screen} = Pipeline.save_finding(task, Map.put(screen, :key, "send-twice"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), code_finding, :fix)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#finding-send-twice") |> render_click()
    assert has_element?(view, "#decide-new_issue-send-twice[aria-pressed=false]", "New issue")
    refute has_element?(view, "#finding-issue")

    view |> element("#decide-new_issue-send-twice") |> render_click()
    _settled = render(view)

    assert has_element?(view, "#decide-new_issue-send-twice[aria-pressed=true]")
    assert has_element?(view, "#finding-outcome", "New issue · filed when you send")
    assert has_element?(view, "#finding-issue[data-filed=false]", "Filed when you send")
    assert has_element?(view, "#finding-issue", "Test Project · Triage · Medium priority")
    assert has_element?(view, "#finding-issue", "A second click sends the same comments twice.")
    assert has_element?(view, "#finding-issue", "Raised in Review of RST-1")
    assert has_element?(view, "#finding-send-twice [data-qa=review_finding_state]", "New issue · filed on Send")
    assert has_element?(view, "#review-finding-footer", "1 to fix · 1 new issue")
    view |> element("#review-send-tray-fold") |> render_click()
    assert has_element?(view, "#review-tray-new-issue-send-twice", "Send stays enabled while a round is on its way")
    assert has_element?(view, "#review-send-tray-hint", "and files 1 new issue.")

    expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: %{spawned | status: :running}}} end)
    {:ok, _started} = Pipeline.start_fix_round(system_scope(), run)
    _settled = render(view)

    %Finding{issue: %Issue{identifier: filed, url: url, title: "Send stays enabled while a round is on its way"}} =
      Finding |> Repo.get_by!(task_id: task.id, key: "send-twice") |> Repo.preload(:issue)

    assert has_element?(view, "#finding-outcome", "New issue · filed as #{filed}")
    assert has_element?(view, "#finding-issue-link[href='#{url}']", filed)
    assert has_element?(view, "#finding-issue[data-filed=true]", "Its ruling can no longer change.")
    assert has_element?(view, "#finding-send-twice [data-qa=review_finding_state]", "New issue · #{filed}")
    refute has_element?(view, "#decide-fix-send-twice")
    refute has_element?(view, "#decide-new_issue-send-twice")
    refute has_element?(view, "#review-tray-new-issue-send-twice")
  end

  test "a finding recommended New issue shows its card before any ruling, and ruling moves on like the other buttons", %{
    conn: conn,
    task: task,
    code: code,
    screen: screen
  } do
    stub(@clock, :monotonic_ms, fn -> 0 end)

    recommended =
      Map.merge(code, %{recommendation: :new_issue, issue_title: "Only members who can edit a task send its comments"})

    {:ok, _first} = Pipeline.save_finding(task, Map.put(recommended, :key, "view-only-send"))
    {:ok, _second} = Pipeline.save_finding(task, Map.put(screen, :key, "send-twice"))
    {:ok, _third} = Pipeline.save_finding(task, Map.merge(recommended, %{key: "leaks-a-token", severity: :nit}))
    {:ok, _pass} = Pipeline.save_review(task)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#finding-view-only-send") |> render_click()
    assert has_element?(view, "#finding-issue[data-filed=false]", "Filed if you rule New issue")
    assert has_element?(view, "[data-qa=finding_recommendation]", "recommends New issue")

    assert has_element?(
             view,
             "#finding-issue [data-qa=finding_issue_title]",
             "Only members who can edit a task send its comments"
           )

    view |> element("#decide-new_issue-view-only-send") |> render_click()
    assert has_element?(view, "#finding-send-twice[aria-current=true]")
    refute has_element?(view, "#finding-issue")

    view |> element("#finding-view-only-send") |> render_click()
    assert has_element?(view, "#finding-issue[data-filed=false]", "Filed when you send")

    view |> element("#finding-leaks-a-token") |> render_click()
    assert has_element?(view, "#finding-issue", "Filed if you rule New issue")

    stub(@clock, :monotonic_ms, fn -> 1_000 end)
    view |> element("#decide-fix-leaks-a-token") |> render_click()
    refute has_element?(view, "#finding-leaks-a-token[aria-current=true]")

    view |> element("#finding-leaks-a-token") |> render_click()
    assert has_element?(view, "#decide-fix-leaks-a-token[aria-pressed=true]")
    refute has_element?(view, "#finding-issue")
  end

  test "the card of a finding recommended New issue stays through a fix round and goes past Review", %{
    conn: conn,
    task: task,
    code: code
  } do
    recommended =
      Map.merge(code, %{
        key: "view-only-send",
        recommendation: :new_issue,
        issue_title: "Only members who can edit a task send its comments"
      })

    {:ok, _finding} = Pipeline.save_finding(task, recommended)
    {:ok, _pass} = Pipeline.save_review(task)

    {:ok, _fixing} = Pipeline.update_task(task, %{stage: :engineer})
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#review-item-findings") |> render_click()
    assert has_element?(view, "#finding-issue", "Filed if you rule New issue")

    {:ok, _finalizing} = Pipeline.update_task(task, %{stage: :finalize})
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#review-item-findings") |> render_click()
    assert has_element?(view, "[data-qa=finding_why]", "Why new issue")
    refute has_element?(view, "#finding-issue")

    {:ok, _merged} = Pipeline.update_task(task, %{stage: :merged})
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#review-item-findings") |> render_click()
    assert has_element?(view, "[data-qa=finding_why]", "Why new issue")
    refute has_element?(view, "#finding-issue")
  end

  test "a task that has left Review offers no + on its findings", %{conn: conn, task: task, code: code} do
    {:ok, _finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _cleaned} = Pipeline.update_task(task, %{cleaned_up_at: DateTime.utc_now()})

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "[data-qa=finding_fix]")
    refute has_element?(view, "[data-qa=finding_comment_add]")
  end

  test "a cleaned-up task at Review draws no tray", %{conn: conn, task: task} do
    {:ok, _pass} = Pipeline.save_review(task)
    File.rm_rf!(task.scratch_path)
    {:ok, _cleaned} = Pipeline.update_task(task, %{cleaned_up_at: DateTime.utc_now()})

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#task-detail")
    refute has_element?(view, "#review-send-tray")
  end

  test "a fix round's note says what it covered, left and tested, and Fixed in names the commit", %{
    conn: conn,
    task: task,
    run: run,
    code: code
  } do
    {:ok, finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), finding, :fix)

    {:ok, _fixed} =
      Finding
      |> Repo.get!(finding.id)
      |> Finding.note_changeset(%{
        status: :fixed,
        fixed_in: "abc1234def",
        note: %{
          round: 1,
          kind: :fix,
          at: DateTime.utc_now(),
          commit: "abc1234def",
          covered: ["lib/rail_web/live/engineer_stage.ex:365"],
          left: ["lib/rail/pipeline/actions/send_diff_comments.ex:22: already checked"],
          test: "test/a_test.exs: refuses a view-only member"
        }
      })
      |> Repo.update()

    {:ok, _pass} = Pipeline.update_run(run, %{status: :finished})
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#finding-view-only-send [data-qa=review_finding_state]", "Fixed in abc1234")
    assert has_element?(view, "[data-qa=finding_fixed_in]", "abc1234")

    assert has_element?(
             view,
             "[data-qa=finding_note]",
             "Fixed in abc1234; covers lib/rail_web/live/engineer_stage.ex:365; leaves " <>
               "lib/rail/pipeline/actions/send_diff_comments.ex:22: already checked; test that failed first: " <>
               "test/a_test.exs: refuses a view-only member"
           )

    assert has_element?(view, "[data-qa=finding_note] + span, [data-qa=finding_note]", "Fix round 1")
  end

  test "the open finding reads Fixed in HEAD's commit, on a gray tint, once Review saves it fixed", %{
    conn: conn,
    user: user,
    task: task,
    head: head,
    code: code
  } do
    {:ok, finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(user_scope(user: user), finding, :fix)
    short = String.slice(head, 0, 7)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#finding-view-only-send") |> render_click()

    assert has_element?(view, "#finding-outcome", "Fix")
    assert has_element?(view, "#finding-severity.bg-red-100", "blocker")

    {:ok, _fixed} =
      Pipeline.save_finding(task, %{
        key: "view-only-send",
        status: "fixed",
        covered: [1, 2],
        test: %{file: "test/a_test.exs", name: "refuses a view-only member"}
      })

    _settled = render(view)
    assert has_element?(view, "#finding-outcome", "Fixed in #{short}")
    assert has_element?(view, "#finding-severity.bg-slate-100", "blocker")
    refute has_element?(view, "#finding-severity.bg-red-100")
    assert has_element?(view, "#finding-view-only-send [data-qa=review_finding_state]", "Fixed in #{short}")
    assert has_element?(view, "[data-qa=finding_fixed_in]", short)
    assert has_element?(view, "[data-qa=finding_note]", "Fixed in #{short}; covers")
  end

  test "while a round runs nothing asks for a call, and the status names the agents at work", %{
    conn: conn,
    project: project,
    task: task,
    run: run,
    code: code
  } do
    {:ok, _finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _run} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})

    for stage <- [:qa, :review] do
      {:ok, role} = Roles.get_role(project_id: project.id, stage: stage)

      {:ok, _checking} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: role.id,
          status: :running,
          conversation_id: "sess_rst_#{stage}",
          started_at: DateTime.utc_now()
        })
    end

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#review-status[data-phase=round]", "Round 1")
    assert has_element?(view, "[data-qa=review_status_agent]", "qa role")
    assert has_element?(view, "[data-qa=review_status_agent]", "Tests the running app")
    assert has_element?(view, "[data-qa=review_status_agent]", "review role")
    assert has_element?(view, "[data-qa=review_status_agent]", "Reads the diff")
    assert has_element?(view, "#review-item-findings [data-qa=review_item_running]")
    refute has_element?(view, "#finish-review")
    assert has_element?(view, "#review-send-tray-hint", "The Review lead is working. Send waits until it stops.")
    assert has_element?(view, "#review-finding-footer", "1 so far · rule once round 1 finishes")
    refute has_element?(view, "#decide-fix-view-only-send")
    refute has_element?(view, "[data-qa=review_finding_state]", "Needs your call")
  end

  test "a round runs while any platform's QA does, though the last one started has finished", %{
    conn: conn,
    project: project,
    task: task
  } do
    {:ok, qa} = Roles.get_role(project_id: project.id, stage: :qa)
    started = DateTime.utc_now()

    for {platform, status, seconds} <- [{nil, :running, 0}, {:ios, :running, 4}, {:android, :finished, 9}] do
      {:ok, _testing} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: qa.id,
          platform: platform,
          status: status,
          started_at: DateTime.shift(started, second: seconds)
        })
    end

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#review-status[data-phase=round]")
    assert has_element?(view, "[data-qa=review_status_agent]", "qa role · Web")
    assert has_element?(view, "[data-qa=review_status_agent]", "qa role · iOS")
    refute has_element?(view, "[data-qa=review_status_agent]", "qa role · Android")
    assert has_element?(view, "#review-item-findings [data-qa=review_item_running]")
  end

  test "CI on the fix commit and CI failed three times show their headline and line, with no log", %{
    conn: conn,
    project: project,
    task: task,
    engineer_run: run,
    head: head
  } do
    {:ok, _project} = Projects.update_project(system_scope(), project, %{ci_command: "mise run ci"})
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _fixing} = Pipeline.update_task(task, %{stage: :engineer})
    {:ok, run} = Pipeline.update_run(run, %{status: :running})
    log = Path.join(System.tmp_dir!(), "rst_ci_#{run.id}.log")
    File.write!(log, "==> rail\nCompiling 14 files (.ex)\nRunning ExUnit\n\n")
    on_exit(fn -> File.rm(log) end)

    {:ok, ci} =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: task.id,
        kind: :ci,
        command: "mise run ci",
        stream_path: log,
        status: :running,
        head_sha: head,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert()

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=findings")
    short = String.slice(head, 0, 7)

    assert has_element?(view, "#review-status[data-phase=ci]", "CI running on #{short} · Round 1")
    refute has_element?(view, "[data-qa=review_status_log]")
    assert has_element?(view, "#review-item-findings[title='Findings: CI running on #{short}']")
    refute has_element?(view, "#finish-review")

    {:ok, _failed} = ci |> OsProcess.changeset(%{status: :finished, exit_code: 1}) |> Repo.update()
    {:ok, _stopped} = Pipeline.update_run(run, %{status: :finished, ci_failure_streak: 3, error: "CI failed 3 times"})
    send(view.pid, {:pipeline_changed, task.id})

    assert has_element?(view, "#review-status[data-phase=ci_failed]", "CI failed 3 times on round 1")
    assert has_element?(view, "[data-qa=review_status_body]", "Read the CI output in its conversation")
    refute has_element?(view, "#review-status", "Review lead")
    refute has_element?(view, "[data-qa=review_status_log]")
    assert has_element?(view, "#review-item-findings [data-qa=review_item_failed]")
  end

  test "with every finding fixed, a fix commit CI failed three times reads failed and offers no Finish review", %{
    conn: conn,
    project: project,
    task: task,
    engineer_run: engineer_run,
    head: head,
    code: code
  } do
    {:ok, _project} = Projects.update_project(system_scope(), project, %{ci_command: "mise run ci"})
    {:ok, finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), finding, :fix)

    {:ok, %Finding{status: :fixed}} =
      Pipeline.save_finding(task, %{
        key: "view-only-send",
        status: "fixed",
        covered: [1, 2],
        test: %{file: "test/send_test.exs", name: "checks the role"}
      })

    {:ok, _fixing} = Pipeline.update_task(task, %{stage: :engineer})
    {:ok, _stopped} = Pipeline.update_run(engineer_run, %{ci_failure_streak: 3, error: "CI failed 3 times"})

    {:ok, _failed} =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: engineer_run.id,
        task_id: task.id,
        kind: :ci,
        command: "mise run ci",
        stream_path: Path.join(System.tmp_dir!(), "rst_ci_failed_#{engineer_run.id}.log"),
        status: :finished,
        exit_code: 1,
        head_sha: head,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert()

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=findings")

    assert has_element?(view, "#review-status[data-phase=ci_failed]")
    refute has_element?(view, "#finish-review")
    refute has_element?(view, "#review-send-tray")
  end

  test "Finish review on a commit CI has not passed says so", %{conn: conn, project: project, task: task, code: code} do
    {:ok, _project} = Projects.update_project(system_scope(), project, %{ci_command: "mise run ci"})
    {:ok, finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), finding, :skip)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#finish-review:not([disabled])") |> render_click()

    assert has_element?(
             view,
             "#review-send-tray-hint",
             "CI has not passed on the fix commit, so the review cannot finish yet."
           )

    assert has_element?(view, "#finish-review")
  end

  test "a fix round in progress counts what is being fixed in the footer, and sends nothing until it ends", %{
    conn: conn,
    task: task,
    engineer_run: engineer_run,
    code: code
  } do
    {:ok, finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), finding, :fix)
    {:ok, fixing} = Pipeline.update_task(task, %{stage: :engineer})
    {:ok, _working} = Pipeline.update_run(engineer_run, %{status: :running})

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=findings")

    assert has_element?(view, "#review-status[data-phase=fixing]")
    assert has_element?(view, "#review-finding-footer", "1 fixing")

    for ci <- [nil, %{state: :running, os_process: %OsProcess{head_sha: nil}, failures: 0, tail: []}] do
      stub(Pipeline, :get_ci_status, fn _run -> ci end)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=findings")

      refute has_element?(view, "#review-send-tray-count")
      refute has_element?(view, "#review-tray-finding-view-only-send")
      refute has_element?(view, "#send-review-tray")
      refute has_element?(view, "#finish-review")
    end

    stub(Pipeline, :get_ci_status, fn _run -> nil end)
    {:ok, _stopped} = engineer_run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished})
    {:ok, _reviewing} = Pipeline.update_task(fixing, %{stage: :review})
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    _settled = render(view)

    assert has_element?(view, "#review-send-tray-count", "1")
    view |> element("#review-send-tray-fold") |> render_click()
    assert has_element?(view, "#review-tray-finding-view-only-send")
    assert has_element?(view, "#send-review-tray:not([disabled])", "Send 1")
  end

  test "the URL names the open finding, and a page opened on it shows that finding", %{
    conn: conn,
    task: task,
    code: code
  } do
    {:ok, _first} = Pipeline.save_finding(task, Map.put(code, :key, "first-finding"))
    {:ok, _second} = Pipeline.save_finding(task, Map.put(code, :key, "second-finding"))
    {:ok, _pass} = Pipeline.save_review(task)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=findings")

    assert_patch(view, ~p"/tasks/#{task.id}?item=findings&finding=first-finding")

    view |> element("#finding-second-finding") |> render_click()

    assert_patch(view, ~p"/tasks/#{task.id}?item=findings&finding=second-finding")

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=findings&finding=second-finding")

    assert has_element?(view, "#finding-second-finding[aria-current=true]")
    assert has_element?(view, "#finding-first-finding[aria-current=false]")

    view |> element("#finding-place-2 > [data-qa=finding_comment_add]") |> render_click()

    assert_patch(view, ~p"/tasks/#{task.id}?item=findings&finding=second-finding&comment=place-1")

    view |> element("#finding-comment-form [data-qa=finding_comment_cancel]") |> render_click()

    assert_patch(view, ~p"/tasks/#{task.id}?item=findings&finding=second-finding")

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=findings&finding=second-finding&comment=place-1")

    assert has_element?(view, "#finding-place-2 #finding-comment-form")

    view |> form("#finding-comment-form", %{"body" => "Typed before the reconnect."}) |> render_change()

    assert has_element?(view, "#finding-comment-body", "Typed before the reconnect.")

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=findings&finding=second-finding&comment=place-9")

    refute has_element?(view, "#finding-comment-form")
    assert_patch(view, ~p"/tasks/#{task.id}?item=findings&finding=second-finding")

    view |> element("#review-item-diff") |> render_click()

    assert_patch(view, ~p"/tasks/#{task.id}?item=diff")
  end

  test "an Update round at Engineer says the engineer merges the default branch, and a failed or stopped one says so",
       %{conn: conn, project: project, task: task, engineer_run: engineer_run} do
    {:ok, _pass} = Pipeline.save_review(task)

    Repo.insert!(%Round{
      task_id: task.id,
      number: 1,
      plan: "## Implementation plan\n\nFirst.",
      approved_at: DateTime.utc_now()
    })

    Repo.insert!(%Round{
      task_id: task.id,
      number: 2,
      plan: "### What changes\n\nBring the branch up to date with `origin/#{project.default_branch}` by merging it in.",
      approved_at: DateTime.utc_now()
    })

    {:ok, _updating} = Pipeline.update_task(task, %{stage: :engineer})
    {:ok, engineer_run} = Pipeline.update_run(engineer_run, %{status: :running, stage_outcome: :in_progress})
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=findings")

    assert has_element?(
             view,
             "#review-status[data-phase=fixing]",
             "Round 2 · Update · Engineer merging origin/#{project.default_branch}"
           )

    refute has_element?(view, "#review-status", "Review lead")

    assert has_element?(
             view,
             "#review-item-findings[title='Findings: Round 2 · Update running'] [data-qa=review_item_running]"
           )

    {:ok, engineer_run} = Pipeline.update_run(engineer_run, %{status: :finished, error: "Claude exited 1\nat line 3"})
    send(view.pid, {:pipeline_changed, task.id})

    assert has_element?(view, "#review-status[data-phase=stalled]", "Round 2 · Engineer failed")
    assert has_element?(view, "[data-qa=review_status_detail]", "Claude exited 1")
    refute has_element?(view, "[data-qa=review_status_detail]", "at line 3")
    assert has_element?(view, "#task-retry")

    assert has_element?(
             view,
             "#review-item-findings[title='Findings: Round 2 · Engineer failed'] [data-qa=review_item_failed]"
           )

    {:ok, _stopped} = Pipeline.update_run(engineer_run, %{error: nil})
    send(view.pid, {:pipeline_changed, task.id})

    assert has_element?(view, "#review-status[data-phase=stalled]", "Round 2 · Engineer stopped")

    assert has_element?(
             view,
             "#review-item-findings[title='Findings: Round 2 · Engineer stopped'] [data-qa=review_item_stopped]"
           )
  end

  test "the next round's status names the commit it re-reviews", %{conn: conn, task: task, run: run} do
    {:ok, _pass} = Pipeline.save_review(task)
    head = Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)
    File.write!(Path.join(task.checkout_path, "HEAD"), head)
    {:ok, _working} = Pipeline.update_run(run, %{status: :running})

    stub(Pipeline, :get_ci_status, fn _run ->
      %{state: :passed, os_process: %OsProcess{head_sha: head}, failures: 0, tail: []}
    end)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#review-status[data-phase=round]", "Round 2 · Re-review of #{String.slice(head, 0, 7)}")
  end

  test "the Demo item plays the recording with its walkthrough, and says what it was recorded on", %{
    conn: conn,
    task: task
  } do
    Repo.insert!(%Demo{
      task_id: task.id,
      title: "Filters",
      summary: "It filters.",
      commit: "7b19e4cabc",
      video: "tasks/#{task.id}/demo/web/demo.webm"
    })

    {:ok, _beat} = Pipeline.save_demo_beat(task, :web, %{recorded_ms: 0, text: "The Engineer tab", criterion: "AC 1"})

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    assert has_element?(view, "#review-item-demo[title='Demo: Recorded on 7b19e4c']")

    view |> element("#review-item-demo") |> render_click()

    assert has_element?(view, "#review-demo [data-qa=review_demo_header]", "Recorded on 7b19e4c")
    assert has_element?(view, "#demo-player [data-qa=demo_title]", "Filters")
    assert has_element?(view, "#demo-video")
    assert has_element?(view, "#demo-beats [data-qa=demo_beat]", "The Engineer tab")
    assert has_element?(view, "[data-qa=demo_beat_criterion]", "AC 1")
  end

  test "with nothing recorded the Demo item says so, and with no browser open the Browser item says so", %{
    conn: conn,
    task: task
  } do
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#review-item-demo") |> render_click()

    assert has_element?(view, "#review-demo [data-qa=review_demo_header]", "None recorded")

    assert has_element?(
             view,
             "[data-qa=review_demo_none]",
             "No demo was recorded: this round's plan did not ask for one."
           )

    view |> element("#review-item-browser") |> render_click()

    assert has_element?(view, "[data-qa=review_browser_none]")
  end

  test "the URL names the item picked, without reading the task again", %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    reject(&Pipeline.get_task/1)

    for item <- ["diff", "screens", "demo", "browser"] do
      view |> element("#review-item-#{item}") |> render_click()
      assert_patch(view, ~p"/tasks/#{task.id}?item=#{item}")
      assert has_element?(view, "#review-pane[data-item=#{item}]")
    end

    view |> element("#review-item-findings") |> render_click()
    assert_patch(view, ~p"/tasks/#{task.id}?item=findings")
    assert has_element?(view, "#review-pane[data-item=findings]")

    view |> element("#review-item-findings") |> render_click()
    _settled = render(view)
    refute_patched(view)
  end

  test "a URL naming an item opens Review on it, and one naming none or an unknown one opens Findings", %{
    conn: conn,
    task: task
  } do
    {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}?item=demo")
    assert html =~ ~s(data-item="demo")
    assert has_element?(view, "#review-item-demo[aria-current=true]")
    assert has_element?(view, "#review-pane[data-item=demo]")

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=whatever")
    assert has_element?(view, "#review-pane[data-item=findings]")

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    assert has_element?(view, "#review-pane[data-item=findings]")
  end

  test "the task's platforms show with where each one's CI stands, and a person adds one the task lacks", %{
    conn: conn,
    task: task
  } do
    {:ok, task} = Pipeline.update_task(task, %{platforms: [:web, :ios]})

    stub(Pipeline, :get_ci_status, fn _run ->
      %{
        state: :failed,
        os_process: nil,
        failures: 1,
        platforms: [%{platform: :web, state: :passed}, %{platform: :ios, state: :failed}]
      }
    end)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=diff")
    assert has_element?(view, "#task-platform-web", "CI passed")
    assert has_element?(view, "#task-platform-ios", "CI failed")
    refute has_element?(view, "#add-platform-ios")

    view |> element("#add-platform-android") |> render_click()
    assert %Task{added_platforms: [:android], platforms: [:android]} = Repo.reload!(task)
  end

  test "Screens shows each platform's QA verdict, and Demo plays the platform picked", %{conn: conn, task: task} do
    {:ok, task} = Pipeline.update_task(task, %{platforms: [:web, :ios]})

    {:ok, _checklist} =
      Pipeline.write_qa_checklist(
        task,
        [%{"key" => "saves", "title" => "The bill saves"}, %{"key" => "total", "title" => "The total adds up"}],
        :ios
      )

    {:ok, _passed} = Pipeline.record_qa_check(task, "saves", "pass", nil, :ios)
    {:ok, _failed} = Pipeline.record_qa_check(task, "total", "fail", "off by a cent", :ios)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=screens")
    assert has_element?(view, "#qa-verdict-ios", "QA on iOS:")
    assert has_element?(view, "#qa-verdict-ios", "1 passed, 1 failed, 0 left")
    assert has_element?(view, "#qa-verdict-ios", "The total adds up")
    refute has_element?(view, "#qa-verdict-web")

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=demo")
    assert has_element?(view, "#demo-platform-web[aria-pressed=true]")
    view |> element("#demo-platform-ios") |> render_click()
    assert has_element?(view, "#demo-platform-ios[aria-pressed=true]")
    view |> element("#demo-platform-web") |> render_click()
    assert has_element?(view, "#demo-platform-web[aria-pressed=true]")
  end

  test "the Browser item offers each tab by QA explorer N or Demo recorder with its account, and the demo's beats", %{
    conn: conn,
    task: task,
    run: run
  } do
    now = DateTime.utc_now()

    for {name, account, at} <- [
          {"explorer-1", "explorer-1@rail.test", now},
          {"demo", "demo@rail.test", DateTime.shift(now, second: 1)}
        ] do
      Repo.insert!(%BrowserSession{task_id: task.id, name: name, account: account, status: :running, started_at: at})
    end

    Repo.insert!(%BrowserSession{task_id: task.id, name: "explorer-2", status: :finished, started_at: now})
    {:ok, _working} = Pipeline.update_run(run, %{status: :running})
    recorder = spawn(fn -> Process.sleep(:infinity) end)
    stub(Tools, :get_browser_recording, fn _task -> recorder end)
    stub(Tools, :get_browser_session, fn _task, "explorer-1" -> self() end)
    stub(Tools, :get_browser_url, fn _task, _name -> "localhost:4012/tasks" end)

    stub(Pipeline, :list_demo_beats, fn _task, _platform ->
      [%DemoBeat{at_ms: 0, text: "One"}, %DemoBeat{at_ms: 1, text: "Two"}]
    end)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#review-item-browser[title='Browser: 1 recording']")
    assert has_element?(view, "#review-item-browser [data-qa=review_item_recording]")
    assert has_element?(view, "#review-item-demo[title='Demo: Recording · 2 beats said so far']")

    view |> element("#review-item-browser") |> render_click()

    assert has_element?(view, "[data-qa=review_browser_summary]", "1 recording, 1 driving")
    assert has_element?(view, "#review-browser-explorer-1[aria-pressed=true]", "QA explorer 1")
    assert has_element?(view, "#review-browser-explorer-1", "explorer-1@rail.test")
    assert has_element?(view, "#review-browser-demo", "Demo recorder")
    refute has_element?(view, "#review-browser-explorer-2")
    assert has_element?(view, "[data-qa=review_browser_url]", "localhost:4012/tasks")

    assert has_element?(view, "[data-qa=review_browser_line]", "Driving · signed in as explorer-1@rail.test")

    view |> element("#review-browser-demo") |> render_click()

    assert has_element?(view, "#review-browser-demo[aria-pressed=true]")

    assert has_element?(
             view,
             "[data-qa=review_browser_line]",
             "Recording · 2 beats said so far · signed in as demo@rail.test"
           )

    assert has_element?(view, "#review-screencast-demo")
  end

  test "a code finding brackets its whole range, and no line outside it or replaced", %{
    conn: conn,
    task: %{checkout_path: checkout} = task,
    head: head,
    code: code
  } do
    File.rm_rf!(Task.repo_path(task))
    git!(System.tmp_dir!(), ["init", "--quiet", "--bare", Task.repo_path(task)])
    git!(checkout, ["init", "--quiet", "-b", task.branch_name])
    identity = ["-c", "user.name=Rail Test", "-c", "user.email=test@rail.local", "-c", "commit.gpgsign=false"]
    git!(checkout, identity ++ ["commit", "--quiet", "--allow-empty", "-m", "base"])

    stub_runner_sync()

    File.write!(
      Path.join(checkout, "example.ex"),
      Enum.map_join(1..12, "", &if(&1 in 3..5, do: "changed #{&1}\n", else: "line #{&1}\n"))
    )

    File.write!(Path.join(checkout, "branch.diff"), """
    diff --git a/example.ex b/example.ex
    index 1111111..2222222 100644
    --- a/example.ex
    +++ b/example.ex
    @@ -1,8 +1,8 @@
     line 1
     line 2
    -line 3
    -line 4
    -line 5
    +changed 3
    +changed 4
    +changed 5
     line 6
     line 7
     line 8
    """)

    {:ok, _finding} =
      Pipeline.save_finding(task, Map.put(%{code | file: "example.ex", line: 3, end_line: 5}, :key, "range"))

    {:ok, _unchanged} =
      Pipeline.save_finding(task, Map.put(%{code | file: "example.ex", line: 10, end_line: 11}, :key, "unchanged"))

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#finding-range") |> render_click()

    assert [{"start", "+ changed 3"}, {"middle", "+ changed 4"}, {"end", "+ changed 5"}] =
             view
             |> render()
             |> Floki.parse_document!()
             |> Floki.find("[data-qa=finding_diff] [data-bracket]")
             |> Enum.map(fn row ->
               {row |> Floki.attribute("data-bracket") |> hd(),
                row |> Floki.text() |> String.split() |> Enum.take(-3) |> Enum.join(" ")}
             end)

    refute has_element?(view, "[data-qa=finding_diff] [data-qa=finding_code_unchanged_chip]")

    view |> element("#finding-unchanged") |> render_click()

    assert has_element?(view, "[data-qa=finding_diff] [data-qa=finding_code_unchanged_chip]")
    assert has_element?(view, "[data-qa=finding_code_unchanged]", "on #{String.slice(head, 0, 7)}")
    assert has_element?(view, "[data-qa=finding_diff] [data-bracket=start]", "line 10")
    assert has_element?(view, "[data-qa=finding_diff] [data-bracket=end]", "line 11")
    refute has_element?(view, "[data-qa=finding_diff] [data-qa=diff_line_row]", "changed")
  end

  test "a Where in a file the branch deletes keeps its box, saying so, with Open in Diff", %{
    conn: conn,
    task: %{checkout_path: checkout} = task,
    code: code
  } do
    File.write!(Path.join(checkout, "branch.diff"), """
    diff --git a/gone.ex b/gone.ex
    deleted file mode 100644
    index 1111111..0000000
    --- a/gone.ex
    +++ /dev/null
    @@ -1,12 +0,0 @@
    #{Enum.map_join(1..12, "", &"-line #{&1}\n")}\
    """)

    {:ok, _finding} =
      Pipeline.save_finding(task, Map.put(%{code | file: "gone.ex", line: 3, end_line: 5}, :key, "deleted"))

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    view |> element("#finding-deleted") |> render_click()

    assert has_element?(view, "[data-qa=finding_diff] [data-qa=finding_code_missing]", "The branch deletes this file.")
    assert has_element?(view, "[data-qa=finding_diff] [data-qa=diff_stat]", "12")
    assert has_element?(view, "[data-qa=finding_open_in_diff][phx-value-file='gone.ex']")
    refute has_element?(view, "[data-qa=finding_diff] [data-qa=diff_hunk]")
  end

  test "after a fix save each card reads covered or left, and before any fix neither", %{
    conn: conn,
    task: task,
    code: code
  } do
    [handler, action] = code.places
    places = [handler, action, %{screen: "Engineer tab, Diff toolbar", label: "Send button"}]
    {:ok, finding} = Pipeline.save_finding(task, Map.merge(code, %{key: "view-only-send", places: places}))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), finding, :fix)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    refute has_element?(view, "[data-qa=finding_place_fix]")

    {:ok, _fixed} =
      Pipeline.save_finding(task, %{
        key: "view-only-send",
        status: "fixed",
        covered: [1, 3],
        left: [%{place: 2, reason: "Already checked there."}],
        test: %{file: "test/a_test.exs", name: "refuses a view-only member"}
      })

    send(view.pid, {:output_saved, task.id})
    _settled = render(view)

    assert has_element?(view, "#finding-place-1 [data-qa=finding_place_fix]", "Covered by fix round 1")
    assert has_element?(view, "#finding-place-2 [data-qa=finding_place_fix]", "Left by fix round 1:")
    assert has_element?(view, "#finding-place-2 [data-qa=finding_place_fix]", "Already checked there.")
    assert has_element?(view, "#finding-place-3 [data-qa=finding_place_fix]", "Covered by fix round 1")
  end

  test "switching findings reads each one's code once, until a commit moves the branch", %{
    conn: conn,
    task: %{checkout_path: checkout} = task,
    code: code
  } do
    {:ok, _first} = Pipeline.save_finding(task, Map.put(code, :key, "first"))
    {:ok, _second} = Pipeline.save_finding(task, Map.put(%{code | line: 1, end_line: nil}, :key, "second"))

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    expect(Git, :load_diff_hunks, fn scope, task, ranges ->
      call_original(Git, :load_diff_hunks, [scope, task, ranges])
    end)

    view |> element("#finding-second") |> render_click()
    view |> element("#finding-first") |> render_click()
    view |> element("#finding-second") |> render_click()
    verify!()

    File.write!(Path.join(checkout, "HEAD"), Base.encode16(:crypto.strong_rand_bytes(20), case: :lower))

    expect(Git, :load_diff_hunks, fn scope, task, ranges ->
      call_original(Git, :load_diff_hunks, [scope, task, ranges])
    end)

    view |> element("#finding-first") |> render_click()
  end

  test "each evidence tab shows its piece: a log's text from the finding, a screenshot as the picture", %{
    conn: conn,
    task: task,
    screen: screen
  } do
    stub_bucket()
    stub(Tools, :get_sandbox_file, fn _task, path -> File.read(path) end)
    qa = Path.join(task.scratch_path, "qa")
    File.mkdir_p!(Path.join(qa, "shots"))
    File.write!(Path.join(qa, "shots/send-twice-1.jpg"), "jpeg bytes")
    File.write!(Path.join(qa, "server.log"), "two deliveries\n")
    File.write!(Path.join(qa, "invoice.pdf"), "%PDF-1.7")
    File.write!(Path.join(qa, "export.bin"), <<0, 159, 146, 150>>)

    evidence = [
      %{name: "Send twice", kind: :screenshot, path: "shots/send-twice-1.jpg", browser: "explorer-1"},
      %{name: "Server log", kind: :log, path: "server.log"},
      %{name: "The invoice", kind: :log, path: "invoice.pdf"},
      %{name: "The export", kind: :log, path: "export.bin"}
    ]

    {:ok, _finding} = Pipeline.save_finding(task, Map.merge(screen, %{key: "send-twice", evidence: evidence}))

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(
             view,
             "#finding-evidence img[alt='Send twice'][src='/tasks/#{task.id}/findings/send-twice/evidence/0']"
           )

    assert has_element?(view, "#finding-evidence-2 .pi-file-pdf")
    assert has_element?(view, "#finding-evidence-3 .pi-file")

    File.rm_rf!(qa)
    view |> element("#finding-evidence-1") |> render_click()
    assert has_element?(view, "#finding-evidence-1[aria-selected=true]")
    assert has_element?(view, "[data-qa=finding_evidence_text]", "two deliveries")
  end

  test "the Demo item counts a single beat said, and a demo saved without its commit reads Recorded", %{
    conn: conn,
    task: task
  } do
    recorder = spawn(fn -> Process.sleep(:infinity) end)
    stub(Tools, :get_browser_recording, fn _task -> recorder end)
    stub(Pipeline, :list_demo_beats, fn _task, _platform -> [%DemoBeat{at_ms: 0, text: "One"}] end)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    assert has_element?(view, "#review-item-demo[title='Demo: Recording · 1 beat said so far']")

    Repo.insert!(%Demo{task_id: task.id, title: "Filters", summary: "It filters.", video: "tasks/#{task.id}/demo.webm"})
    stub(Tools, :get_browser_recording, fn _task -> nil end)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    assert has_element?(view, "#review-item-demo[title='Demo: Recorded']")
  end

  test "a task that has moved on from Review offers no fix round", %{conn: conn, task: task, code: code} do
    {:ok, _finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _merged} = Pipeline.update_task(task, %{stage: :merged})

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#finding-view-only-send")
    refute has_element?(view, "#review-send-tray")
    refute has_element?(view, "#decide-fix-view-only-send")
  end

  test "a fix round that is refused says why", %{conn: conn, task: task, code: code} do
    {:ok, finding} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), finding, :fix)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    for {{reason, said}, index} <-
          Enum.with_index(
            nothing_to_start: "There is nothing to send: the review is finished.",
            dispatch_disabled: "Dispatch is off, so the Review lead was not resumed.",
            stage_running: "The Review lead is working. Send waits until it stops.",
            invalid_stage: "This task is at Merged, not Review.",
            undecided_findings: "1 finding needs a ruling. Nothing was sent.",
            undecided_findings: "2 findings need a ruling. Nothing was sent."
          ) do
      error =
        case {reason, index} do
          {:invalid_stage, _index} -> {:invalid_stage, :merged}
          {:undecided_findings, index} -> {:undecided_findings, index - 3}
          {reason, _index} -> reason
        end

      expect(Pipeline, :start_fix_round, fn _scope, _run -> {:error, error} end)
      view |> element("#send-review-tray") |> render_click()

      assert has_element?(view, "#review-send-tray-hint", said)
    end
  end

  describe "the Learnings item" do
    setup %{project: project, task: task} do
      {:ok, task} =
        Pipeline.update_task(task, %{stage: :finalize, pr_number: 77, marked_ready_at: DateTime.utc_now()})

      {:ok, curator} = Roles.get_role(project_id: project.id, stage: :curator)

      {:ok, curator_run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: curator.id,
          status: :finished,
          stage_outcome: :done,
          conversation_id: "sess_rst_curator",
          started_at: DateTime.utc_now()
        })

      %{task: task, curator_run: curator_run}
    end

    test "a task with no curator run has no Learnings item, and its URL opens Findings", %{
      conn: conn,
      task: task,
      curator_run: curator_run
    } do
      Repo.delete!(curator_run)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")

      refute has_element?(view, "#review-item-learnings")
      assert has_element?(view, "#review-pane[data-item=findings]")
    end

    test "lists each proposal as New, Rewrite, Retire or Promote with the rule it would make and the one it replaces", %{
      conn: conn,
      project: project,
      task: task
    } do
      old = learning(project, %{rule: "Each diff comment is sent as it is written.", kind: :decision}, status: :active)
      gone = learning(project, %{rule: "Run assets.build before QA.", kind: :environment}, status: :active)
      missed = learning(project, %{rule: "Assign :ag_grid in mount.", kind: :convention}, status: :active)

      {:ok, add} =
        Learnings.save_task_proposal(task, %{
          action: "add",
          title: "Broadcast after every write",
          rule: "Broadcast diff_comments after the transaction commits.",
          why: "The Diff tab kept sent comments as unsent.",
          kind: "convention",
          roles: ["engineer", "review"],
          path_glob: "lib/rail/pipeline/**"
        })

      {:ok, rewrite} =
        Learnings.save_task_proposal(task, %{
          action: "rewrite",
          target: old.id,
          title: "One round",
          rule: "Diff comments go to the engineer together.",
          kind: "decision"
        })

      {:ok, retire} =
        Learnings.save_task_proposal(task, %{action: "retire", target: gone.id, summary: "Setup builds the assets."})

      {:ok, promote} =
        Learnings.save_task_proposal(task, %{
          action: "promote",
          target: missed.id,
          promote_to: "credo_check",
          summary: "Missed on DIS-2296 and DIS-1631."
        })

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")

      assert has_element?(view, "#review-item-learnings[aria-current=true][title='Learnings: 4 to decide']")
      assert has_element?(view, "#review-item-learnings [data-qa=review_item_badge]", "4")
      assert has_element?(view, "#plan-chat #chat-input")
      assert has_element?(view, "#task-learnings-count", "4 proposals · 4 to decide")

      assert has_element?(view, "#proposal-#{add.id}", "New")
      assert has_element?(view, "#proposal-#{add.id} h3", "Broadcast after every write")

      assert has_element?(
               view,
               "#proposal-#{add.id} [data-qa=proposal-draft]",
               "Engineer, Reviewer · lib/rail/pipeline/**"
             )

      assert has_element?(view, "#proposal-#{add.id} [data-qa=proposal-draft]", "The Diff tab kept sent comments")
      refute has_element?(view, "#proposal-#{add.id} [data-qa=proposal-removed]")

      assert has_element?(view, "#proposal-#{rewrite.id}", "Rewrite")
      assert has_element?(view, "#proposal-#{rewrite.id} [data-qa=proposal-removed]", "Each diff comment is sent")
      assert has_element?(view, "#proposal-#{rewrite.id} [data-qa=proposal-draft]", "go to the engineer together")

      assert has_element?(view, "#proposal-#{retire.id}", "Retire")
      assert has_element?(view, "#proposal-#{retire.id} [data-qa=proposal-removed]", "Run assets.build before QA.")
      assert has_element?(view, "#proposal-#{retire.id} [data-qa=proposal-summary]", "Setup builds the assets.")
      refute has_element?(view, "#proposal-#{retire.id} [data-qa=proposal-draft]")

      assert has_element?(view, "#proposal-#{promote.id}", "Promote")
      assert has_element?(view, "#proposal-#{promote.id} [data-qa=proposal-promote]", "Assign :ag_grid in mount.")

      assert has_element?(
               view,
               "#proposal-#{promote.id} [data-qa=proposal-promote]",
               "Approving opens an issue to make this a lint check"
             )

      assert has_element?(view, "#proposal-#{promote.id} [data-qa=proposal-summary]", "Missed on DIS-2296")
      refute has_element?(view, "#proposal-#{promote.id} [data-qa=proposal-removed]")
    end

    test "Approve and Reject toggle a choice that changes no rule and lets the task merge", %{
      conn: conn,
      project: project,
      task: task
    } do
      {:ok, add} = Learnings.save_task_proposal(task, %{action: "add", rule: "Lock the row.", kind: "convention"})
      old = learning(project, %{rule: "Send each comment.", kind: :decision}, status: :active)

      {:ok, rewrite} =
        Learnings.save_task_proposal(task, %{
          action: "rewrite",
          target: old.id,
          rule: "Send them as one.",
          kind: "decision"
        })

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")

      view |> element("#approve-proposal-#{add.id}") |> render_click()
      assert has_element?(view, "#approve-proposal-#{add.id}[aria-pressed=true]")
      assert has_element?(view, "#reject-proposal-#{add.id}[aria-pressed=false]")
      assert has_element?(view, "#proposal-#{add.id} [data-qa=proposal-choice]", "Approved by Dana · applies on merge")
      assert %Learning{status: :proposed} = Repo.get!(Learning, add.learning_id)
      assert has_element?(view, "#review-item-learnings [data-qa=review_item_badge]", "1")

      view |> element("#reject-proposal-#{add.id}") |> render_click()
      assert has_element?(view, "#reject-proposal-#{add.id}[aria-pressed=true]")
      assert has_element?(view, "#proposal-#{add.id} [data-qa=proposal-choice]", "Rejected by Dana · final on merge")

      view |> element("#approve-proposal-#{rewrite.id}") |> render_click()
      assert %Learning{status: :active} = Repo.reload!(old)
      assert has_element?(view, "#task-learnings-count", "2 proposals · 0 to decide")
      assert has_element?(view, "#review-item-learnings[title='Learnings: Nothing to decide']")
      assert :ok = Pipeline.check_learnings(task)
    end

    test "a proposal decided in another tab says so on its card and changes nothing, and another task's is left", %{
      conn: conn,
      project: project,
      task: task
    } do
      {:ok, add} = Learnings.save_task_proposal(task, %{action: "add", rule: "Lock the row.", kind: "convention"})
      other = learnings_task(project, "RST-2", :finalize)
      {:ok, theirs} = Learnings.save_task_proposal(other, %{action: "add", rule: "Theirs.", kind: "qa"})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")

      {:ok, _elsewhere} = Learnings.reject_learning_proposal(system_scope(), add)
      view |> with_target("#task-detail") |> render_click("approve_proposal", %{"id" => add.id})

      assert has_element?(view, "#proposal-#{add.id} [data-qa=task-proposal-error]", "Already decided.")
      assert has_element?(view, "#proposal-#{add.id} [data-qa=proposal-rejected]", "Rejected")
      assert %Learning{status: :proposed} = Repo.get!(Learning, add.learning_id)

      view |> with_target("#task-detail") |> render_click("approve_proposal", %{"id" => theirs.id})
      assert {:ok, %{status: :pending}} = Learnings.get_learning_proposal(theirs.id)
    end

    test "a decision by someone with no name shows their login, and one the daily pass made shows nobody's", %{
      conn: conn,
      task: task
    } do
      {:ok, nameless} =
        Users.register_oauth_user(%{github_id: "rst-nameless", login: "sam-ok", email: "sam-ok@rst.example"})

      {:ok, first} = Learnings.save_task_proposal(task, %{action: "add", rule: "Lock the row.", kind: "qa"})
      {:ok, second} = Learnings.save_task_proposal(task, %{action: "add", rule: "Broadcast.", kind: "qa"})
      {:ok, _rejected} = Learnings.reject_learning_proposal(Rail.Scope.for_user(nameless), first)
      {:ok, _approved} = Learnings.approve_learning_proposal(system_scope(), second)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")

      assert has_element?(view, "#proposal-#{first.id} [data-qa=proposal-rejected]", "Rejected by sam-ok")
      assert view |> element("#proposal-#{second.id} [data-qa=proposal-approved]") |> render() =~ ~r/>\s*Approved\s*</
    end

    test "with nothing saved the item says the curator is reading, found nothing, or failed", %{
      conn: conn,
      task: task,
      curator_run: curator_run
    } do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")
      assert has_element?(view, "#task-learnings-empty", "No proposals")
      assert has_element?(view, "#task-learnings-count", "0 proposals · 0 to decide")
      assert has_element?(view, "#review-item-learnings[title='Learnings: Nothing to decide']")

      {:ok, reading} = Pipeline.update_run(curator_run, %{status: :running, stage_outcome: :in_progress})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")
      assert has_element?(view, "#task-learnings-empty", "The curator is reading this task")
      assert has_element?(view, "#review-item-learnings [data-qa=review_item_running]")
      assert has_element?(view, "#review-item-learnings[title='Learnings: Curator reading']")

      {:ok, waiting} = Pipeline.update_run(reading, %{status: :waiting_for_usage})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")
      assert has_element?(view, "#review-item-learnings [data-qa=review_item_running]")
      assert has_element?(view, "#review-item-learnings[title='Learnings: Curator waiting']")

      {:ok, _failed} = Pipeline.update_run(waiting, %{status: :failed, error: "Exited with code 1"})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")
      assert has_element?(view, "#task-learnings-empty", "No proposals yet")
      assert has_element?(view, "#review-item-learnings [data-qa=review_item_failed]")
      assert has_element?(view, "#review-item-learnings[title='Learnings: Curator failed']")
    end

    test "a failed curator with a proposal still to decide says both on its item", %{
      conn: conn,
      task: task,
      curator_run: curator_run
    } do
      {:ok, _failed} =
        Pipeline.update_run(curator_run, %{status: :failed, stage_outcome: :in_progress, error: "Exited with code 1"})

      {:ok, _proposal} = Learnings.save_task_proposal(task, %{action: "add", rule: "Lock it.", kind: "qa"})

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")
      assert has_element?(view, "#review-item-learnings[title='Learnings: Curator failed, 1 to decide']")
      assert has_element?(view, "#review-item-learnings [data-qa=review_item_badge]", "1")
    end

    test "a long rule with no spaces wraps inside its card", %{conn: conn, task: task} do
      rule = String.duplicate("a", 400)
      {:ok, add} = Learnings.save_task_proposal(task, %{action: "add", rule: rule, kind: "qa"})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=learnings")

      assert has_element?(view, "#proposal-#{add.id} h3.break-words", rule)
      assert has_element?(view, "#proposal-#{add.id} [data-qa=proposal-draft] .break-words", rule)
    end
  end

  describe "the Comments item" do
    setup %{project: project} do
      {:ok, grace} =
        Users.register_oauth_user(%{
          github_id: "rst-grace-#{System.unique_integer([:positive])}",
          login: "grace-#{System.unique_integer([:positive])}",
          name: "Grace",
          email: "grace-#{System.unique_integer([:positive])}@rst.example"
        })

      {:ok, grace} = Users.update_user(system_scope(), grace, %{project_ids: [project.id]})
      %{grace: grace}
    end

    test "a task nobody has commented on says there are no comments yet", %{conn: conn, task: task} do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")

      assert has_element?(view, "#review-item-comments[aria-current=true][title='Comments: Every comment on the task']")
      assert has_element?(view, "[data-qa=comments_count]", "0")
      assert has_element?(view, "#comments-empty", "No comments yet")
      refute has_element?(view, "#comment-list")
    end

    test "lists the newest comment first with You on the reader's own, and Oldest first puts the oldest at the top", %{
      conn: conn,
      task: task,
      run: run,
      user: user,
      grace: grace
    } do
      diff = %{path: "lib/a.ex", line_kind: :added, line: 3, line_text: "x = 1", filter: :branch, body: "Name it."}
      {:ok, %{id: mine}} = Pipeline.create_diff_comment(user_scope(user: user), task, diff)
      [%{id: theirs}] = Pipeline.append_run_events(run.id, nil, ["[human:#{grace.id}] Keep the numbering."])
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#review-item-comments") |> render_click()

      assert has_element?(view, "#review-pane[data-item=comments] [data-qa=comments_count]", "2")

      assert ["comment-#{theirs}", "comment-#{mine}"] ==
               view |> render() |> Floki.parse_document!() |> Floki.attribute("[data-qa=comment_row]", "id")

      assert has_element?(view, "#comment-#{mine} [data-qa=comment_author]", "You")
      assert has_element?(view, "#comment-#{mine} [data-qa=comment_unsent]", "Not sent")
      assert has_element?(view, "#comment-#{mine} [data-qa=comment_opens]", "Open in Diff")
      assert has_element?(view, "#comment-#{theirs} [data-qa=comment_author]", "Grace")
      assert has_element?(view, "#comment-#{theirs} [data-qa=comment_opens]", "Open the conversation")
      assert has_element?(view, "#comment-#{theirs} [data-qa=comment_body]", "Keep the numbering.")

      view |> element("#comment-order-oldest") |> render_click()

      assert ["comment-#{mine}", "comment-#{theirs}"] ==
               view |> render() |> Floki.parse_document!() |> Floki.attribute("[data-qa=comment_row]", "id")

      assert has_element?(view, "#comment-order-oldest[aria-pressed=true]")
    end

    test "clicking a finding comment selects its finding, and one gone since the list was drawn does nothing", %{
      conn: conn,
      task: task,
      user: user,
      code: code,
      screen: screen
    } do
      {:ok, _first} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
      {:ok, second} = Pipeline.save_finding(task, Map.put(screen, :key, "send-twice"))
      {:ok, _pass} = Pipeline.save_review(task)
      on = %{"finding_id" => second.id, "piece" => "fix", "body" => "Disable it sooner."}
      {:ok, %{id: id}} = Pipeline.create_finding_comment(user_scope(user: user), task, on)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")

      view |> with_target("#task-detail") |> render_click("open_comment", %{"kind" => "finding", "id" => "fcm_gone"})
      assert has_element?(view, "#review-pane[data-item=comments]")

      assert has_element?(view, "#comment-#{id}", "send-twice · Fix")
      view |> element("#comment-#{id}") |> render_click()

      assert has_element?(view, "#review-pane[data-item=findings]")
      assert has_element?(view, "[data-qa=review_finding][aria-current=true]", "Send stays enabled")
    end

    test "clicking a screen comment opens its state over the page, and the Screens grid once the state is gone", %{
      conn: conn,
      task: task,
      user: user
    } do
      Req.Test.stub(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

      {:ok, _shot} =
        Pipeline.save_screen(task, %{key: "toolbar", label: "Toolbar", file: "screens/toolbar/1.jpg", picture: "jpeg"})

      scope = user_scope(user: user)
      {:ok, %{id: id}} = Pipeline.create_screen_comment(scope, task, %{"key" => "toolbar", "body" => "Fold it."})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")

      assert has_element?(view, "#comment-#{id} [data-qa=comment_opens]", "Open the screen")
      view |> element("#comment-#{id}") |> render_click()

      assert has_element?(view, "#review-pane[data-item=screens]")
      assert has_element?(view, "#screen-view", "Toolbar")

      Repo.delete_all(Screen)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")

      assert has_element?(view, "#comment-#{id} [data-qa=comment_shot_gone]", "No shot of this screen now")
      assert has_element?(view, "#comment-#{id} [data-qa=comment_body]", "Fold it.")
      view |> element("#comment-#{id}") |> render_click()

      assert has_element?(view, "#review-pane[data-item=screens] [data-qa=review_screens_none]")
      refute has_element?(view, "#screen-view")
    end
  end

  describe "with the branch's commits" do
    setup %{task: %{checkout_path: checkout} = task} do
      File.rm_rf!(Task.repo_path(task))
      git!(System.tmp_dir!(), ["init", "--quiet", "--bare", Task.repo_path(task)])
      git!(checkout, ["init", "--quiet", "-b", task.branch_name])
      identity = ["-c", "user.name=Rail Test", "-c", "user.email=test@rail.local", "-c", "commit.gpgsign=false"]
      git!(checkout, identity ++ ["commit", "--quiet", "--allow-empty", "-m", "base"])

      stub_runner_sync()

      engineer = Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)
      fix = Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)

      a = """
      diff --git a/a.ex b/a.ex
      new file mode 100644
      index 0000000..1111111
      --- /dev/null
      +++ b/a.ex
      @@ -0,0 +1,2 @@
      +defmodule A do
      +end
      """

      b = """
      diff --git a/b.ex b/b.ex
      new file mode 100644
      index 0000000..2222222
      --- /dev/null
      +++ b/b.ex
      @@ -0,0 +1,2 @@
      +defmodule B do
      +end
      """

      File.write!(Path.join(checkout, "a.ex"), "defmodule A do\nend\n")
      File.write!(Path.join(checkout, "#{engineer}.diff"), a)
      File.write!(Path.join(checkout, "log"), "#{engineer} Implement\n")
      File.write!(Path.join(checkout, "HEAD"), engineer)
      {:ok, %{round: 1}} = Pipeline.save_review(task)
      File.write!(Path.join(checkout, "b.ex"), "defmodule B do\nend\n")
      File.write!(Path.join(checkout, "#{fix}.diff"), b)
      File.write!(Path.join(checkout, "log"), "#{fix} Fix round 1\n", [:append])
      File.write!(Path.join(checkout, "HEAD"), fix)
      File.write!(Path.join(checkout, "branch.diff"), a <> b)

      stub(Git, :load_branch_history, fn task, _rounds ->
        stat = fn name ->
          files =
            case File.read(Path.join(task.checkout_path, name)) do
              {:ok, patch} -> parse_diff(patch)
              {:error, :enoent} -> []
            end

          %{
            files: length(files),
            additions: Enum.sum_by(files, & &1.additions),
            deletions: Enum.sum_by(files, & &1.deletions)
          }
        end

        case File.read(Path.join(task.checkout_path, "log")) do
          {:ok, log} ->
            commits =
              for line <- log |> String.split("\n", trim: true) |> Enum.reverse(),
                  [sha, label] <- [String.split(line, " ", parts: 2)] do
                Map.merge(
                  %{
                    sha: sha,
                    short_sha: String.slice(sha, 0, 7),
                    parent: String.duplicate("0", 40),
                    subject: label,
                    at: DateTime.utc_now(),
                    label: label,
                    merge?: false,
                    main?: false,
                    merged: nil,
                    conflicts: 0
                  },
                  stat.("#{sha}.diff")
                )
              end

            Map.merge(%{base: "main", head: hd(commits).short_sha, commits: commits}, stat.("branch.diff"))

          {:error, _unreadable} ->
            %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
        end
      end)

      %{engineer: engineer, fix: fix}
    end

    test "clicking a diff comment written in a commit opens Diff on that commit at its file", %{
      conn: conn,
      task: task,
      user: user,
      engineer: engineer
    } do
      comment = %{path: "a.ex", line_kind: :added, line: 1, line_text: "defmodule A do", filter: :commit}
      attrs = Map.merge(comment, %{commit: engineer, body: "Name it."})
      {:ok, %{id: id}} = Pipeline.create_diff_comment(user_scope(user: user), task, attrs)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")

      assert has_element?(view, "#comment-#{id}", "a.ex:1")
      view |> element("#comment-#{id}") |> render_click()

      assert has_element?(view, "#review-pane[data-item=diff] #diff-commit-picker", "Implement")
      assert has_element?(view, "[data-qa='diff_file_section'][data-path='a.ex'] #diff-comment-#{id}")
      refute has_element?(view, "[data-qa='diff_file_section'][data-path='b.ex']")
      assert_push_event(view, "diff:scroll_to", %{id: "diff-comment-" <> ^id})
    end

    test "the Diff item counts the commits and lines and opens on the whole branch, and with no screens the " <>
           "Screens item says so, where a state a stale page names opens nothing",
         %{conn: conn, task: task} do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#review-item-diff[title='Diff: 2 commits · +4 -0']")

      view |> element("#review-item-diff") |> render_click()

      assert has_element?(view, "#review-pane[data-item=diff] #diff-commit-picker", "Whole branch")
      assert has_element?(view, "[data-qa='diff_file_section'][data-path='a.ex']")
      assert has_element?(view, "[data-qa='diff_file_section'][data-path='b.ex']")

      view |> element("#review-item-screens") |> render_click()

      assert has_element?(view, "[data-qa=review_screens_count]", "0")
      assert has_element?(view, "[data-qa=review_screens_none]", "No screens yet.")
      refute has_element?(view, "[data-qa=review_screens_on]")

      view |> with_target("#task-detail") |> render_click("open_screen", %{"key" => "gone"})

      assert has_element?(view, "[data-qa=review_screens_none]")
    end

    test "Raised in, Fixed in and Open in Diff open their commit at the finding's file, or the branch without it", %{
      conn: conn,
      task: task,
      code: code,
      engineer: engineer
    } do
      {:ok, finding} = Pipeline.save_finding(task, Map.put(%{code | file: "a.ex", line: 1}, :key, "view-only-send"))
      {:ok, _fixed} = finding |> Ecto.Changeset.change(fixed_in: engineer) |> Repo.update()
      {:ok, _pass} = Pipeline.save_review(task)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("[data-qa=finding_raised_in] [data-qa=finding_commit_link]") |> render_click()

      assert_patch(view, ~p"/tasks/#{task.id}?item=diff")
      assert has_element?(view, "#review-pane[data-item=diff] #diff-commit-picker", "Whole branch")
      assert has_element?(view, "#diff-scroller[data-scroll-to='a.ex']")
      assert has_element?(view, "[data-qa='diff_file_section'][data-path='a.ex']")

      view |> element("#review-item-findings") |> render_click()
      view |> element("[data-qa=finding_fixed_in] [data-qa=finding_commit_link]") |> render_click()

      assert has_element?(view, "#diff-commit-picker", "Implement")
      assert has_element?(view, "[data-qa='diff_file_section'][data-path='a.ex']")
      refute has_element?(view, "[data-qa='diff_file_section'][data-path='b.ex']")

      view |> with_target("#task-detail") |> render_click("open_diff", %{"commit" => String.duplicate("0", 40)})

      assert has_element?(view, "#diff-commit-picker", "Whole branch")
    end

    test "every place's code shows in its card, and each card's Open in Diff puts its file in front", %{
      conn: conn,
      task: task,
      code: code
    } do
      places = [
        %{file: "b.ex", line: 1, label: "the module"},
        %{file: "a.ex", line: 1, end_line: 2, label: "the other module"},
        %{file: "b.ex", line: 2},
        %{screen: "Engineer tab", label: "Send button", steps: ["Open the tab", "Click Send"]}
      ]

      finding = %{code | file: "b.ex", line: 1, end_line: nil, places: places}
      {:ok, _finding} = Pipeline.save_finding(task, Map.put(finding, :key, "four-places"))

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      refute has_element?(view, "[data-qa=finding_diff]")
      assert has_element?(view, "#finding-place-1 [data-qa=finding_place_where]")
      assert has_element?(view, "#finding-place-1 [data-bracket=only]", "defmodule B do")
      assert has_element?(view, "#finding-place-2 [data-bracket=start]", "defmodule A do")
      assert has_element?(view, "#finding-place-2 [data-bracket=end]", "end")
      assert has_element?(view, "#finding-place-3 [data-bracket=only]", "end")
      assert has_element?(view, "#finding-place-4 ol li", "Click Send")
      refute has_element?(view, "#finding-place-4 [data-qa=finding_code]")

      view |> element("#finding-place-2-open-in-diff") |> render_click()

      assert has_element?(view, "#review-pane[data-item=diff] #diff-commit-picker", "Whole branch")
      assert has_element?(view, "#diff-scroller[data-scroll-to='a.ex']")

      view |> element("#review-item-findings") |> render_click()
      view |> element("#finding-place-1-open-in-diff") |> render_click()

      assert has_element?(view, "#diff-commit-picker", "Fix round 1")
      assert has_element?(view, "[data-qa='diff_file_section'][data-path='b.ex']")
      refute has_element?(view, "[data-qa='diff_file_section'][data-path='a.ex']")
    end

    test "the Screens item shows each state's one shot, and the screen view steps through them in the grid's order", %{
      conn: conn,
      task: %{checkout_path: checkout} = task,
      screen: screen
    } do
      {:ok, %{round: 2}} = Pipeline.save_review(task)
      latest = Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)
      File.write!(Path.join(checkout, "log"), "#{latest} Fix round 2\n", [:append])
      File.write!(Path.join(checkout, "HEAD"), latest)

      for {key, label} <- [{"toolbar", "Toolbar"}, {"file-list-after-send", "File list just after Send"}] do
        Req.Test.stub(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

        {:ok, _shot} =
          Pipeline.save_screen(task, %{key: key, label: label, file: "screens/#{key}/1.jpg", picture: "jpeg"})
      end

      {:ok, _cited} =
        Pipeline.save_finding(
          task,
          screen
          |> Map.put(:key, "send-twice")
          |> Map.put(:evidence, [%{name: "The list", kind: :screenshot, path: "screens/file-list-after-send/1.jpg"}])
        )

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#review-item-screens[title='Screens: 2 screens · on #{String.slice(latest, 0, 7)}']")

      view |> element("#review-item-screens") |> render_click()

      assert has_element?(view, "[data-qa=review_screens_count]", "2")
      assert has_element?(view, "[data-qa=review_screens_on]", "latest taken on #{String.slice(latest, 0, 7)}")
      assert has_element?(view, "#screen-file-list-after-send", "Fix round 2")
      refute has_element?(view, "#screen-file-list-after-send", "earlier")

      assert has_element?(
               view,
               "#screen-file-list-after-send img[src^='/tasks/#{task.id}/screens/file-list-after-send?at=']"
             )

      view |> element("#screen-file-list-after-send") |> render_click()

      assert has_element?(view, "#screen-view-position", "1 of 2")
      assert has_element?(view, "#screen-view-name", "File list just after Send")
      assert has_element?(view, "#screen-view-previous[aria-disabled=true]")

      view |> element("#screen-view-next") |> render_click()
      assert has_element?(view, "#screen-view-name", "Toolbar")
      assert has_element?(view, "#screen-view-next[aria-disabled=true]")
      view |> element("#screen-view-next") |> render_click()
      assert has_element?(view, "#screen-view-name", "Toolbar")

      view |> element("#screen-view-panel") |> render_keydown(%{"key" => "ArrowLeft"})
      assert has_element?(view, "#screen-view-name", "File list just after Send")
      view |> element("#screen-view-panel") |> render_keydown(%{"key" => "ArrowLeft"})
      view |> element("#screen-view-panel") |> render_keydown(%{"key" => "Enter"})
      assert has_element?(view, "#screen-view-position", "1 of 2")
      view |> element("#screen-view-panel") |> render_keydown(%{"key" => "ArrowRight"})
      assert has_element?(view, "#screen-view-position", "2 of 2")
      view |> element("#screen-view-previous") |> render_click()

      view |> element("#screen-view-comment") |> render_click()
      assert has_element?(view, "#screen-view-comment[aria-pressed=true]")
      refute has_element?(view, "#screen-view-panel[phx-window-keydown]")
      view |> with_target("#task-detail") |> render_hook("screen_key", %{"key" => "ArrowRight"})
      assert has_element?(view, "#screen-view-name", "File list just after Send")
      view |> element("#screen-comment-form [data-qa=screen_comment_cancel]") |> render_click()
      assert has_element?(view, "#screen-view-panel[phx-window-keydown]")

      view |> element("#screen-view-close") |> render_click()
      refute has_element?(view, "#screen-view")
      assert has_element?(view, "#screen-file-list-after-send")

      view |> element("#screen-file-list-after-send") |> render_click()
      view |> element("[data-qa=screen_finding]", "Send stays enabled") |> render_click()
      assert_patch(view, ~p"/tasks/#{task.id}?item=findings")
      refute has_element?(view, "#screen-view")
      assert has_element?(view, "#review-pane[data-item=findings]")
      assert has_element?(view, "[data-qa=review_finding_detail]", "Send stays enabled")
    end

    test "a comment saved in the screen view shows there, on its card and in the tray, also after Finish review", %{
      conn: conn,
      task: task,
      run: run
    } do
      Req.Test.stub(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

      {:ok, _shot} =
        Pipeline.save_screen(task, %{key: "toolbar", label: "Toolbar", file: "screens/toolbar/1.jpg", picture: "jpeg"})

      {:ok, %{round: 2}} = Pipeline.save_review(task)
      {:ok, _finished} = Pipeline.start_fix_round(system_scope(), run)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      refute has_element?(view, "#review-send-tray")
      view |> element("#review-item-screens") |> render_click()
      view |> element("#screen-toolbar") |> render_click()
      view |> element("#screen-view-comment") |> render_click()
      view |> form("#screen-comment-form", %{"body" => "   "}) |> render_submit()
      assert has_element?(view, "#screen-comment-form")
      view |> form("#screen-comment-form", %{"body" => "The count wraps."}) |> render_change()
      view |> form("#screen-comment-form", %{"body" => "The count wraps."}) |> render_submit()

      refute has_element?(view, "#screen-comment-form")
      assert has_element?(view, "#screen-view [data-qa=screen_comment]", "The count wraps.")
      assert has_element?(view, "#screen-toolbar [data-qa=screen_card_unsent]", "1 not sent")
      view |> element("#review-send-tray-fold") |> render_click()
      assert has_element?(view, "#review-send-tray [data-kind=screen]", "The count wraps.")

      assert has_element?(
               view,
               "#review-send-tray-hint",
               "The review is finished. Send reopens it with a fix round on your comments."
             )

      expect(Tools, :start_os_process, fn spawned, ["-p", prompt | _rest] ->
        assert prompt =~ "The count wraps."
        {:ok, %OsProcess{run: %{spawned | status: :running}}}
      end)

      view |> element("#send-review-tray", "Send 1") |> render_click()
      _settled = render(view)

      refute has_element?(view, "#screen-view [data-qa=screen_comment]")
      refute has_element?(view, "[data-qa=screen_card_unsent]")
      assert has_element?(view, "#review-item-findings[title='Findings: Fix round 2 · writing the fix plan']")
    end

    test "a screen comment takes pictures, a picture the box cannot take comes back out with why, and pictures alone save",
         %{conn: conn, task: task} do
      bucket = stub_bucket()

      {:ok, _shot} =
        Pipeline.save_screen(task, %{key: "toolbar", label: "Toolbar", file: "screens/toolbar/1.jpg", picture: "jpeg"})

      {:ok, _pass} = Pipeline.save_review(task)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-screens") |> render_click()
      view |> element("#screen-toolbar") |> render_click()
      view |> element("#screen-view-comment") |> render_click()

      view
      |> file_input("#screen-comment-form", :comment_images, [
        %{name: "notes.pdf", content: "PDF", type: "application/pdf"}
      ])
      |> preflight_upload()

      view |> element("#screen-comment-form") |> render_change(%{"_target" => ["comment_images"]})

      assert has_element?(view, "#screen-comment-form-image-error", "notes.pdf is not a PNG, JPEG, GIF or WebP picture.")
      refute has_element?(view, "[data-qa=screen_comment_attachments]")

      view
      |> file_input("#screen-comment-form", :comment_images, [%{name: "wrap.png", content: "PNG", type: "image/png"}])
      |> render_upload("wrap.png")

      assert has_element?(view, "[data-qa=screen_comment_attachments] [title='wrap.png']")
      view |> form("#screen-comment-form", %{"body" => ""}) |> render_submit()

      refute has_element?(view, "#screen-comment-form")
      assert [%{body: "", images: [file]}] = Repo.all(Rail.Pipeline.Schemas.ScreenComment)
      assert bucket_objects(bucket)["tasks/#{task.id}/attachments/#{file}"] == {"image/png", "PNG"}
      assert has_element?(view, "#screen-view [data-qa=screen_comment] img[src='/tasks/#{task.id}/attachments/#{file}']")
    end

    test "Edit changes a comment in the screen view and Remove takes it out, and a state a retake took away closes it", %{
      conn: conn,
      task: task,
      user: user
    } do
      Req.Test.stub(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

      {:ok, _shot} =
        Pipeline.save_screen(task, %{key: "toolbar", label: "Toolbar", file: "screens/toolbar/1.jpg", picture: "jpeg"})

      {:ok, _comment} =
        Pipeline.create_screen_comment(user_scope(user: user), task, %{"key" => "toolbar", "body" => "Hi."})

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-screens") |> render_click()
      view |> element("#screen-toolbar") |> render_click()
      view |> element("#screen-view [data-qa=comment_edit]") |> render_click()
      view |> form("#screen-view [data-qa=comment_edit_form]", %{"body" => "Hi there."}) |> render_submit()
      _settled = render(view)
      assert has_element?(view, "#screen-view [data-qa=screen_comment]", "Hi there.")
      view |> element("#screen-view [data-qa=screen_comment_remove]") |> render_click()

      refute has_element?(view, "#screen-view [data-qa=screen_comment]")
      view |> with_target("#task-detail") |> render_click("remove_screen_comment", %{"id" => "scm_gone"})

      Repo.delete_all(Screen)
      send(view.pid, {:output_saved, task.id})
      _settled = render(view)

      refute has_element?(view, "#screen-view")
    end

    test "a saved comment a task that moved on refuses says why", %{conn: conn, task: task} do
      Req.Test.stub(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

      {:ok, _shot} =
        Pipeline.save_screen(task, %{key: "toolbar", label: "Toolbar", file: "screens/toolbar/1.jpg", picture: "jpeg"})

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-screens") |> render_click()
      view |> element("#screen-toolbar") |> render_click()
      view |> element("#screen-view-comment") |> render_click()

      for {reason, said} <- [
            cleaned_up: "This task is cleaned up, so it takes no more comments.",
            not_found: "That screen is gone: a retake or a cleanup removed it."
          ] do
        expect(Pipeline, :create_screen_comment, fn _scope, _task, _attrs, _images -> {:error, reason} end)
        view |> form("#screen-comment-form", %{"body" => "Fold it."}) |> render_submit()

        assert has_element?(view, "#review-error", said)
      end
    end

    test "the Diff item of a task whose checkout is gone says nothing has changed", %{conn: conn, task: task} do
      {:ok, _gone} = Pipeline.update_task(task, %{checkout_path: "/tmp/gone_#{System.unique_integer([:positive])}"})

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-diff") |> render_click()

      assert has_element?(view, "[data-qa=diff_empty_state]", "Nothing has been changed on this branch yet.")
    end

    test "a retake that lands while a state is open shows its new shot", %{conn: conn, task: task} do
      Req.Test.stub(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

      {:ok, _only} =
        Pipeline.save_screen(task, %{key: "toolbar", label: "Toolbar", file: "screens/toolbar/1.jpg", picture: "jpeg"})

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-screens") |> render_click()
      view |> element("#screen-toolbar") |> render_click()

      assert has_element?(view, "#screen-view-picture-toolbar-1")
      refute has_element?(view, "#screen-view-position")

      Req.Test.stub(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

      {:ok, _retaken} =
        Pipeline.save_screen(task, %{key: "toolbar", label: "Toolbar", file: "screens/toolbar/2.jpg", picture: "jpeg"})

      send(view.pid, {:output_saved, task.id})
      _settled = render(view)
      _settled = render(view)

      assert has_element?(view, "#screen-view-picture-toolbar-2")
    end

    test "a demo the branch has moved past says so in slate with Re-record, and the rail marks it", %{
      conn: conn,
      task: task,
      run: run,
      engineer: engineer,
      fix: fix
    } do
      Repo.insert!(%Demo{
        task_id: task.id,
        title: "Filters",
        summary: "It filters.",
        commit: engineer,
        video: "tasks/demo.webm"
      })

      short = String.slice(engineer, 0, 7)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#review-item-demo[title='Demo: Recorded on #{short}, 1 commit ago; may be out of date']")
      assert has_element?(view, "#review-item-demo [data-qa=review_item_stale]")

      view |> element("#review-item-demo") |> render_click()

      assert has_element?(view, "#demo-stale button", short)
      assert has_element?(view, "#demo-stale", "1 commit ago; may be out of date")
      expect(Pipeline, :record_demo, fn _scope, _task, nil -> {:ok, run} end)
      view |> element("#demo-rerecord") |> render_click()
      refute has_element?(view, "#review-error")

      expect(Pipeline, :record_demo, fn _scope, _task, nil -> {:error, :stage_running} end)
      view |> element("#demo-rerecord") |> render_click()
      assert has_element?(view, "#review-error", "Something is still running on this task.")

      expect(Pipeline, :record_demo, fn _scope, _task, nil -> {:error, {:step_off, :demo}} end)
      view |> element("#demo-rerecord") |> render_click()
      assert has_element?(view, "#review-error", "The demo is off for this workflow.")

      view |> element("#demo-stale button", short) |> render_click()
      assert has_element?(view, "#review-pane[data-item=diff] #diff-commit-picker", "Implement")

      Repo.update_all(Demo, set: [commit: fix])

      {:ok, latest, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(latest, "#review-item-demo[title='Demo: Recorded on #{String.slice(fix, 0, 7)}']")
      refute has_element?(latest, "#review-item-demo [data-qa=review_item_stale]")
      latest |> element("#review-item-demo") |> render_click()
      refute has_element?(latest, "#demo-stale")
    end

    test "a task whose workflow turned the demo off shows Demo dimmed as off, and offers no Re-record", %{
      conn: conn,
      task: task,
      engineer: engineer
    } do
      Repo.preload(task, :issue).issue |> Ecto.Changeset.change(skipped_steps: [:demo]) |> Repo.update!()

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#review-item-demo[title='Demo: Off for this workflow'] [data-qa=review_item_off]")
      view |> element("#review-item-demo") |> render_click()
      assert has_element?(view, "#review-demo-off", "The demo is off for this workflow")
      refute has_element?(view, "[data-qa=review_demo_none]")

      Repo.insert!(%Demo{
        task_id: task.id,
        title: "Filters",
        summary: "It filters.",
        commit: engineer,
        video: "tasks/demo.webm"
      })

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=demo")

      assert has_element?(view, "#demo-stale")
      refute has_element?(view, "#demo-rerecord")
      refute has_element?(view, "#review-item-demo [data-qa=review_item_stale]")
    end

    test "a demo on a commit the branch no longer has is stale, with nothing to open", %{conn: conn, task: task} do
      gone = Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)

      Repo.insert!(%Demo{
        task_id: task.id,
        title: "Filters",
        summary: "It filters.",
        commit: gone,
        video: "tasks/demo.webm"
      })

      short = String.slice(gone, 0, 7)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(
               view,
               "#review-item-demo[title='Demo: Recorded on #{short}, which the branch no longer has; may be out of date']"
             )

      assert has_element?(view, "#review-item-demo [data-qa=review_item_stale]")

      view |> element("#review-item-demo") |> render_click()

      assert has_element?(view, "[data-qa=demo_stale]", "Recorded on #{short}, which the branch no longer has")
      assert has_element?(view, "#demo-rerecord")
      refute has_element?(view, "#demo-stale button[phx-click=open_diff]")
    end

    test "a demo two commits behind counts them, and a Re-record Review cannot take says why", %{
      conn: conn,
      task: %{checkout_path: checkout} = task,
      engineer: engineer
    } do
      Repo.insert!(%Demo{
        task_id: task.id,
        title: "Filters",
        summary: "It filters.",
        commit: engineer,
        video: "tasks/demo.webm"
      })

      later = Base.encode16(:crypto.strong_rand_bytes(20), case: :lower)
      File.write!(Path.join(checkout, "log"), "#{later} Fix round 1\n", [:append])
      File.write!(Path.join(checkout, "HEAD"), later)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-demo") |> render_click()

      assert has_element?(view, "#demo-stale", "2 commits ago; may be out of date")

      for {reason, said} <- [
            no_stage_run: "Review has no run to ask yet.",
            chat_unavailable: "The Review lead has no conversation to ask yet."
          ] do
        expect(Pipeline, :record_demo, fn _scope, _task, nil -> {:error, reason} end)
        view |> element("#demo-rerecord") |> render_click()

        assert has_element?(view, "#review-error", said)
      end
    end

    test "Re-record waits while the Review lead works", %{conn: conn, task: task, run: run, engineer: engineer} do
      Repo.insert!(%Demo{
        task_id: task.id,
        title: "Filters",
        summary: "It filters.",
        commit: engineer,
        video: "tasks/demo.webm"
      })

      {:ok, _working} = Pipeline.update_run(run, %{status: :running})

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      view |> element("#review-item-demo") |> render_click()

      assert has_element?(view, "#demo-rerecord[disabled]")
    end
  end

  describe "the fix plan" do
    setup %{task: task, run: run, user: user, code: code, screen: screen} do
      stub(Git, :list_branch_paths, fn task, paths ->
        MapSet.new(Enum.filter(paths, &File.regular?(Path.join(task.checkout_path, &1))))
      end)

      {:ok, view_only} = Pipeline.save_finding(task, Map.put(code, :key, "view-only-send"))
      {:ok, twice} = Pipeline.save_finding(task, Map.put(screen, :key, "send-twice"))
      {:ok, _pass} = Pipeline.save_review(task)
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), view_only, :fix)
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), twice, :fix)
      diff = %{path: "lib/a.ex", line_kind: :added, line: 3, line_text: "x = 1", filter: :branch}
      {:ok, _comment} = Pipeline.create_diff_comment(user_scope(user: user), task, Map.put(diff, :body, "Name it."))

      expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      {:ok, _started} = Pipeline.start_fix_round(user_scope(user: user), run)

      plan =
        "Two fixes.\n\n### What changes\n\n#### `view-only-send`\n\nCheck the role.\n\n#### `send-twice`\n\n" <>
          "Disable Send.\n\n#### Comment 1\n\nNamed.\n\n### File-level changes\n\n" <>
          "#### `lib/rail/send.ex`\n\nChecks the role. For `view-only-send`.\n\n```elixir sketch\ndef go, do: :ok\n```\n\n" <>
          "#### `lib/rail_web/tray.ex`\n\nDisables Send. For `send-twice` and comment 1.\n\n```elixir sketch\ndef go, do: :ok\n```"

      %{plan: plan, diff: diff, view_only: view_only, twice: twice}
    end

    test "while the lead writes it, Fix plan runs under Findings with no Approve anywhere", %{conn: conn, task: task} do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#review-item-plan[title='Plan: Writing the plan'] [data-qa=review_item_running]")
      assert has_element?(view, "#review-status", "Fix round 1 · Review lead writing the fix plan")
      refute has_element?(view, "#approve-fix-plan")

      view |> element("#review-item-plan") |> render_click()
      assert has_element?(view, "#fix-plan-empty", "Writing the fix plan")
      assert has_element?(view, "#fix-plan-empty", "On the 2 findings ruled Fix and comment 1.")
    end

    test "the round picker opens each round's plan, its changes first, and the URL keeps the round", %{
      conn: conn,
      task: task,
      run: run,
      plan: plan
    } do
      Repo.insert!(%Round{
        task_id: task.id,
        number: 1,
        plan: "## Implementation plan\n\nFirst.",
        approved_at: DateTime.utc_now()
      })

      Repo.insert!(%Round{
        task_id: task.id,
        number: 2,
        plan:
          "Fix the nil.\n\n### Changes to the plan\n\n- Criteria: vendor becomes tag, as Ada asked.\n\n### What changes\n\nGuard it.",
        approved_at: DateTime.utc_now()
      })

      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#review-item-plan") |> render_click()
      assert has_element?(view, "#plan-round-select option[value=next][selected]", "Round 3 · waiting on approval")
      assert has_element?(view, "#fix-plan-sheet")

      view |> form("#plan-rounds", %{"round" => "2"}) |> render_change()
      assert_patch(view, ~p"/tasks/#{task.id}?item=plan&round=2")
      assert has_element?(view, "#round-plan-changes", "vendor becomes tag, as Ada asked")
      assert has_element?(view, "#round-plan-body", "Guard it.")
      refute has_element?(view, "#round-plan-body", "vendor becomes tag")

      view |> form("#plan-rounds", %{"round" => "1"}) |> render_change()
      assert has_element?(view, "#task-item-plan #plan-stage")

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan&round=2")
      assert has_element?(view, "#round-plan-approved", "Round 2")

      view |> form("#plan-rounds", %{"round" => "next"}) |> render_change()
      assert has_element?(view, "#fix-plan-sheet")
    end

    test "Approve waits while QA still works on the round", %{
      conn: conn,
      project: project,
      task: task,
      run: run,
      plan: plan
    } do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, role} = Roles.get_role(project_id: project.id, stage: :qa)

      {:ok, qa} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: role.id,
          status: :running,
          conversation_id: "sess_rst_qa_approve",
          started_at: DateTime.utc_now()
        })

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      refute has_element?(view, "#approve-fix-plan")

      {:ok, _done} = Pipeline.update_run(qa, %{status: :finished, stage_outcome: :done})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      assert has_element?(view, "#approve-fix-plan")
    end

    test "a turn that stopped before a plan was saved leaves nothing to approve", %{conn: conn, task: task, run: run} do
      {:ok, _stopped} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")

      assert has_element?(view, "#review-item-plan[title='Plan: No plan'] [data-qa=review_item_stopped]")
      assert has_element?(view, "#fix-plan-empty", "No fix plan")
      refute has_element?(view, "#approve-fix-plan")
    end

    test "a waiting plan reads under Findings, opens full pane with its items and files, and Approve sits in the " <>
           "header, which says why for every refusal but a replaced plan",
         %{conn: conn, task: task, run: run, plan: plan} do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(
               view,
               "#review-item-plan[title='Plan: Waiting on your approval'] [data-qa=review_item_waiting]"
             )

      assert has_element?(view, "#review-status[data-phase=waiting]", "Fix round 1 · Fix plan waiting on your approval")
      assert has_element?(view, "#decide-fix-view-only-send")
      assert has_element?(view, "#decide-skip-view-only-send")
      assert has_element?(view, "#approve-fix-plan", "Start fix round")
      assert has_element?(view, "#review-send-tray-hint", "saves a revised fix plan in place of this one")
      refute has_element?(view, "#finish-review")

      view |> element("#review-status-open-fix-plan") |> render_click()
      assert has_element?(view, "#review-pane[data-item=fix_plan] #fix-plan-item-view-only-send")
      assert has_element?(view, "#fix-plan-item-send-twice")
      assert has_element?(view, "#fix-plan-item-comment-1", "Name it.")
      assert has_element?(view, "#fix-plan-group-web #fix-plan-card-2", "lib/rail_web/tray.ex")
      assert has_element?(view, "#fix-plan-item-send-twice a[href='#fix-plan-card-2']", "tray.ex")
      assert_patch(view, ~p"/tasks/#{task.id}?item=fix_plan")

      for {reason, said} <- [
            {{:fix_plan_not_waiting, :outdated}, "A ruling changed since that plan was saved. Nothing started."},
            {{:fix_plan_not_waiting, :approved}, "That fix plan is already approved."},
            {{:fix_plan_not_waiting, :revising}, "The lead is revising that fix plan. Nothing started."},
            {:no_fix_plan, "There is no fix plan waiting on approval."},
            {{:unanswered_questions, 1}, "Answer or dismiss the open question first. Nothing started."},
            {{:unanswered_questions, 2}, "Answer or dismiss the 2 open questions first. Nothing started."},
            {{:undecided_findings, 1}, "Rule the finding that still needs a ruling first. Nothing started."},
            {{:undecided_findings, 2}, "Rule the 2 findings that still need a ruling first. Nothing started."},
            {{:unfiled_issues, 1}, "Send from the tray first to file the new issue you ruled. Nothing started."},
            {{:unfiled_issues, 2}, "Send from the tray first to file the 2 new issues you ruled. Nothing started."},
            {{:unsent_comments, 1}, "Send or remove your unsent comment first."},
            {:stage_running, "Something is still running on this task."}
          ] do
        expect(Pipeline, :approve_fix_plan, fn _scope, _run, 1 -> {:error, reason} end)
        view |> element("#approve-fix-plan") |> render_click()
        assert has_element?(view, "#review-error", said)
      end
    end

    test "Start fix round stays disabled, saying why, while the reader has a comment unsent or a finding unruled",
         %{conn: conn, task: task, run: run, plan: plan, user: user, diff: diff, code: code} do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, comment} = Pipeline.create_diff_comment(user_scope(user: user), task, Map.put(diff, :body, "Also this."))
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(view, "#approve-fix-plan[disabled][title='Send or remove your unsent comment first.']")

      {:ok, _removed} = Pipeline.delete_diff_comment(user_scope(user: user), comment)
      render(view)
      assert has_element?(view, "#approve-fix-plan:not([disabled])")

      raised = Map.merge(code, %{key: "raised-late", recommendation: :skip})
      Repo.insert!(Finding.raise_changeset(%Finding{task_id: task.id, round: 1}, raised))
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert has_element?(
               view,
               "#approve-fix-plan[disabled][title='Rule the finding that still needs a ruling first.']"
             )
    end

    test "a card for a file the task already changed opens it in the Diff item",
         %{conn: conn, task: task, run: run, plan: plan} do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      File.mkdir_p!(Path.join(task.checkout_path, "lib/rail"))
      File.write!(Path.join(task.checkout_path, "lib/rail/send.ex"), "changed\n")
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")

      assert has_element?(view, "#fix-plan-card-1 [data-qa=plan_card_diff]", "lib/rail/send.ex")
      refute has_element?(view, "#fix-plan-card-2 [data-qa=plan_card_diff]")

      view |> element("#fix-plan-card-1 [data-qa=plan_card_diff]") |> render_click()
      assert has_element?(view, "#review-pane[data-item=diff]")
    end

    test "a reader marks a card of the waiting plan reviewed, and a mark from another round does not stand",
         %{conn: conn, task: task, run: run, plan: plan, user: user} do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, _earlier} = Git.set_file_viewed(user_scope(user: user), task, :fix_plan, "lib/rail_web/tray.ex", "0-x", true)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")

      assert has_element?(view, "#fix-plan-reviewed-count", "0 of 2 reviewed")
      assert has_element?(view, "#fix-plan-card-2[data-state=unreviewed]")

      view |> element("#fix-plan-card-1 [data-qa=plan_card_reviewed]") |> render_click()

      assert has_element?(view, "#fix-plan-reviewed-count", "1 of 2 reviewed")
      assert has_element?(view, "#fix-plan-card-1[data-state=reviewed]")
      assert %{"lib/rail/send.ex" => "1-" <> _digest} = Git.list_viewed_files(user_scope(user: user), task, :fix_plan)

      view |> element("#fix-plan-card-1 [data-qa=plan_card_reviewed]") |> render_click()
      assert has_element?(view, "#fix-plan-card-1[data-state=unreviewed]")
    end

    test "clicking a comment on the next round's plan opens the plan waiting on approval", %{
      conn: conn,
      task: task,
      run: run,
      plan: plan,
      user: user
    } do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})

      attrs = %{
        target: :fix_plan,
        element_kind: :paragraph,
        element_label: "view-only-send · paragraph 1",
        element_occurrence: 1,
        element_text: "Check the role.",
        body: "Say which role."
      }

      {:ok, %{id: id}} = Pipeline.create_plan_comment(user_scope(user: user), Repo.reload!(run), attrs)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")

      assert has_element?(view, "#comment-#{id}", "Next round's plan")
      view |> element("#comment-#{id}") |> render_click()

      assert has_element?(view, "#review-pane[data-item=fix_plan] #fix-plan-pane")
    end

    test "a sent comment on the next round's plan opens it as it read, after approval too, and What changed after " <>
           "compares only that round's saves",
         %{conn: conn, task: task, run: run, plan: plan, user: user} do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})

      attrs = %{
        target: :fix_plan,
        element_kind: :paragraph,
        element_label: "view-only-send · paragraph 1",
        element_occurrence: 1,
        element_text: "Check the role.",
        body: "Say which role."
      }

      {:ok, %{id: id}} = Pipeline.create_plan_comment(user_scope(user: user), Repo.reload!(run), attrs)
      Repo.update_all(from(c in PlanComment, where: c.id == ^id), set: [status: :sent, updated_at: DateTime.utc_now()])

      {:ok, _other_round} =
        task
        |> DocumentVersion.changeset(%{target: :fix_plan, round: 2, fields: %{plan: "Another round."}})
        |> Repo.insert()

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")
      view |> element("#comment-#{id}") |> render_click()

      assert has_element?(
               view,
               "#review-pane[data-item=fix_plan] #fix-plan-as-of #as-of-bar",
               "The next round's plan as it read"
             )

      assert has_element?(view, "#as-of-view-after[disabled]", "Not revised since")

      {:ok, _revised} =
        Pipeline.save_fix_plan(task, %{"plan" => String.replace(plan, "Check the role.", "Check the role first.")})

      Repo.update_all(from(f in FixPlan, where: f.task_id == ^task.id),
        set: [approved_at: DateTime.utc_now(), approved_by: "Ada"]
      )

      _settled = render(view)

      assert has_element?(view, "#review-pane[data-item=fix_plan] #fix-plan-as-of #fix-plan-sheet", "Check the role.")
      refute has_element?(view, "#fix-plan-as-of", "Check the role first.")
      assert has_element?(view, "#fix-plan-sheet #document-comment-#{id}[data-sent]", "Say which role.")
      refute has_element?(view, "#fix-plan-as-of [data-qa='line_comment_add']")
      refute has_element?(view, "#approve-fix-plan")

      view |> element("#as-of-view-after") |> render_click()

      assert has_element?(view, "#as-of-revision", "Revised by the Review lead")
      assert has_element?(view, "#as-of-revision", "1 line removed, 1 added")
      assert has_element?(view, "#what-changed [data-change='removed'] #document-comment-#{id}")
      assert has_element?(view, "#what-changed [data-change='added']", "Check the role first.")
      refute has_element?(view, "#what-changed", "Another round.")

      view |> element("#as-of-latest") |> render_click()

      refute has_element?(view, "#fix-plan-as-of")
      assert has_element?(view, "#review-pane[data-item=plan]")
    end

    test "an unsent comment on the next round's plan opens the plan as it is now", %{
      conn: conn,
      task: task,
      run: run,
      plan: plan,
      user: user
    } do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})

      attrs = %{
        target: :fix_plan,
        element_kind: :paragraph,
        element_label: "view-only-send · paragraph 1",
        element_occurrence: 1,
        element_text: "Check the role.",
        body: "Say which role."
      }

      {:ok, %{id: id}} = Pipeline.create_plan_comment(user_scope(user: user), Repo.reload!(run), attrs)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")
      view |> element("#comment-#{id}") |> render_click()

      assert has_element?(view, "#review-pane[data-item=fix_plan] #fix-plan-sheet")
      refute has_element?(view, "#fix-plan-as-of")
    end

    test "the fix_plan item in the URL opens the plan on load, where a line takes a comment for the review agent, " <>
           "shown under it and in the tray, until removed",
         %{conn: conn, task: task, run: run, plan: plan, user: user} do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      key = "paragraph-#{:erlang.phash2({"Check the role.", 1})}"

      assert has_element?(view, "#review-item-plan[aria-current=true]")
      assert has_element?(view, "#fix-plan-sheet")

      assert has_element?(view, "#plan-chat #conversation-tab-root")
      view |> element("#line-fix_plan-#{key} [data-qa=line_comment_add]") |> render_click()

      assert has_element?(
               view,
               "#document-comment-form-#{key} [aria-label='Comment on Fix finding view-only-send, paragraph 1']"
             )

      view |> form("#document-comment-form-#{key}", %{"body" => ""}) |> render_submit()
      assert has_element?(view, "#document-comment-form-#{key}")

      view |> form("#document-comment-form-#{key}", %{"body" => "Say which role."}) |> render_submit()
      refute has_element?(view, "#document-comment-form-#{key}")
      assert has_element?(view, "#line-fix_plan-#{key} + [data-qa=line_comments]", "Say which role.")
      assert has_element?(view, "#plan-comment-tray-count", "1")

      view |> element("#plan-comment-tray-fold") |> render_click()
      assert has_element?(view, "#plan-comment-tray", "Next round's plan")

      [comment] = Pipeline.list_plan_comments(user_scope(user: user), task)
      assert %{target: :fix_plan, element_text: "Check the role.", element_occurrence: 1} = comment

      view |> element("#line-fix_plan-#{key} + [data-qa=line_comments] [phx-click=remove_plan_comment]") |> render_click()
      refute has_element?(view, "[data-qa=line_comments]", "Say which role.")
    end

    test "a line of the waiting plan takes a comment of pictures alone, and a picture's remove takes it out of the box",
         %{conn: conn, task: task, run: run, plan: plan, user: user} do
      bucket = stub_bucket()
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      key = "paragraph-#{:erlang.phash2({"Check the role.", 1})}"
      box = "#document-comment-form-#{key}"
      picture = [%{name: "role.png", content: "PNG", type: "image/png"}]

      view |> element("#line-fix_plan-#{key} [data-qa=line_comment_add]") |> render_click()
      view |> file_input(box, :comment_images, picture) |> render_upload("role.png")
      assert has_element?(view, "#{box} [title='role.png']")

      view |> element("#{box} [data-qa='image-chip-remove']") |> render_click()
      refute has_element?(view, "#{box} [data-qa='image-chip']")

      view |> file_input(box, :comment_images, picture) |> render_upload("role.png")
      view |> form(box, %{"body" => ""}) |> render_submit()
      refute has_element?(view, box)

      assert [%{target: :fix_plan, body: "", images: [file]}] = Pipeline.list_plan_comments(user_scope(user: user), task)
      assert bucket_objects(bucket)["tasks/#{task.id}/attachments/#{file}"] == {"image/png", "PNG"}
    end

    test "a box on the waiting plan keeps what is typed and cancels, and a stale event or a refused save changes nothing",
         %{conn: conn, task: task, run: run, plan: plan, user: user} do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      key = "paragraph-#{:erlang.phash2({"Disable Send.", 1})}"
      detail = with_target(view, "#task-detail")

      render_click(detail, "open_document_comment", %{"doc" => "fix_plan", "key" => "paragraph-gone"})
      render_click(detail, "change_plan_comment", %{"body" => "No box."})
      render_click(detail, "save_plan_comment", %{"body" => "No box."})
      render_click(detail, "remove_plan_comment", %{"id" => "pcm_gone"})
      refute has_element?(view, "[data-qa=document_comment]")

      view |> element("#line-fix_plan-#{key} [data-qa=line_comment_add]") |> render_click()
      view |> form("#document-comment-form-#{key}", %{"body" => "Half"}) |> render_change()
      assert has_element?(view, "#document-comment-body-#{key}", "Half")

      view |> element("#document-comment-form-#{key} [data-qa=document_comment_cancel]") |> render_click()
      refute has_element?(view, "#document-comment-form-#{key}")

      view |> element("#line-fix_plan-#{key} [data-qa=line_comment_add]") |> render_click()
      run |> Repo.reload!() |> Ecto.Changeset.change(conversation_id: nil) |> Repo.update!()
      view |> form("#document-comment-form-#{key}", %{"body" => "Too late."}) |> render_submit()

      refute has_element?(view, "#document-comment-form-#{key}")
      assert has_element?(view, "#review-error")
      assert Pipeline.list_plan_comments(user_scope(user: user), task) == []
    end

    test "an approved plan takes no comments on its lines", %{conn: conn, task: task, run: run, plan: plan} do
      {:ok, saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      assert has_element?(view, "#fix-plan-sheet [data-qa=line_comment_add]")

      {:ok, _approved} = Pipeline.approve_fix_plan(system_scope(), run, saved.version)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      refute has_element?(view, "[data-qa=line_comment_add]")
    end

    test "ruling a Fix finding Don't fix withdraws Approve and marks the change everywhere, and ruling it back undoes it",
         %{conn: conn, task: task, run: run, plan: plan, view_only: view_only, twice: twice} do
      stub(@clock, :monotonic_ms, fn -> 0 end)

      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#finding-view-only-send") |> render_click()
      view |> element("#decide-skip-view-only-send") |> render_click()
      _settled = render(view)

      refute has_element?(view, "#approve-fix-plan")
      assert has_element?(view, "#review-item-plan[title='Plan: Out of date']")
      assert has_element?(view, "#review-status[data-phase=outdated]", "Fix round 1 · Fix plan out of date")
      assert has_element?(view, "#finding-view-only-send", "Don't fix · changed since the plan")
      assert has_element?(view, "#finding-ruling-changed", "Ruling changed since the fix plan · was Fix")
      view |> element("#review-send-tray-fold") |> render_click()
      assert has_element?(view, "#review-tray-ruling-view-only-send", "Don't fix, was Fix")
      assert has_element?(view, "#review-send-tray-hint", "The fix plan is out of date. Send asks the lead to revise it.")

      view |> element("#review-item-plan") |> render_click()
      assert has_element?(view, "#fix-plan-outdated code", "view-only-send")
      assert has_element?(view, "#fix-plan-outdated", "view-only-send changed from Fix to Don't fix after")
      refute has_element?(view, "#fix-plan-outdated", "`")
      assert has_element?(view, "#fix-plan-item-view-only-send [data-qa=fix_plan_item_changed]", "Now Don't fix")

      view |> element("#review-item-findings") |> render_click()
      stub(@clock, :monotonic_ms, fn -> 1_000 end)
      view |> element("#decide-fix-view-only-send") |> render_click()
      _settled = render(view)

      assert has_element?(view, "#approve-fix-plan")
      refute has_element?(view, "#review-send-tray-count")
      refute has_element?(view, "#review-tray-ruling-view-only-send")
      refute has_element?(view, "#finding-ruling-changed")
      assert has_element?(view, "#review-item-plan[title='Plan: Waiting on your approval']")

      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), view_only, :skip)
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), twice, :skip)
      view |> element("#review-item-plan") |> render_click()

      assert has_element?(
               view,
               "#fix-plan-outdated",
               "view-only-send changed from Fix to Don't fix and send-twice changed from Fix to Don't fix after"
             )

      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), twice, :new_issue)
      view |> element("#review-item-plan") |> render_click()
      assert has_element?(view, "#fix-plan-outdated", "send-twice changed from Fix to New issue after")
      assert has_element?(view, "#fix-plan-item-send-twice [data-qa=fix_plan_item_changed]", "Now New issue")
    end

    test "a Send while the plan waits leaves the plan revising on what it carried, with no Approve", %{
      conn: conn,
      task: task,
      run: run,
      user: user,
      plan: plan,
      diff: diff
    } do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, _comment} = Pipeline.create_diff_comment(user_scope(user: user), task, Map.put(diff, :body, "And this."))
      {:ok, _comment} = Pipeline.create_diff_comment(user_scope(user: user), task, Map.put(diff, :body, "And that."))
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      _settled = render(view)

      expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      view |> element("#send-review-tray", "Send 2") |> render_click()
      _settled = render(view)

      refute has_element?(view, "#approve-fix-plan")
      assert has_element?(view, "#review-item-plan[title='Plan: Revising']")
      assert has_element?(view, "#fix-plan-revising", "Revising on comments 2 and 3.")
      assert has_element?(view, "#fix-plan-sheet")

      {:ok, _stopped} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      assert has_element?(view, "#fix-plan-revising", "The lead stopped before it saved the revised plan")
      assert has_element?(view, "#review-item-plan[title='Plan: Revision stopped']")
    end

    test "a revision on nothing ruled Fix that the lead ended without saving offers Finish review, which closes it", %{
      conn: conn,
      task: task,
      run: run,
      user: user,
      plan: plan,
      diff: diff,
      view_only: view_only,
      twice: twice
    } do
      {:ok, _no_pr} = Pipeline.update_task(task, %{pr_number: nil})
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), view_only, :skip)
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), twice, :skip)
      {:ok, _comment} = Pipeline.create_diff_comment(user_scope(user: user), task, Map.put(diff, :body, "Custom?"))
      expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      {:ok, _sent} = Pipeline.start_fix_round(user_scope(user: user), run)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      refute has_element?(view, "#finish-review")

      {:ok, _failed} =
        run
        |> Repo.reload!()
        |> Pipeline.update_run(%{
          status: :finished,
          stage_outcome: :in_progress,
          error: "The review agent did not save the round's plan."
        })

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      refute has_element?(view, "#approve-fix-plan")
      assert has_element?(view, "#review-send-tray-hint", "Finish review drops the fix plan and closes the review.")

      view |> element("#finish-review:not([disabled])") |> render_click()

      assert %Task{stage: :finalize} = Repo.reload!(task)
      assert Pipeline.read_fix_plan(task) == nil
      assert %Run{error: nil, stage_outcome: :done} = Repo.reload!(run)
    end

    test "a plan revised on a dropped finding and a new comment still lays out what it covers, not ticked as the round",
         %{conn: conn, task: task, run: run, user: user, plan: plan, diff: diff, view_only: view_only} do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), view_only, :skip)
      {:ok, _comment} = Pipeline.create_diff_comment(user_scope(user: user), task, Map.put(diff, :body, "And this."))
      expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      {:ok, _sent} = Pipeline.start_fix_round(user_scope(user: user), run)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")

      assert has_element?(view, "#fix-plan-item-view-only-send a[href='#fix-plan-card-1']", "send.ex")
      refute has_element?(view, "#fix-plan-item-comment-2")
      assert has_element?(view, "#plan-summary", "Both Fix findings and comment 1 covered, before the last Send")
    end

    test "the approved round at Engineer says what the engineer fixes, and a question it asks is the way on", %{
      conn: conn,
      task: task,
      run: run,
      engineer_run: engineer_run,
      plan: plan
    } do
      Repo.insert!(%Round{
        task_id: task.id,
        number: 1,
        plan: "## Implementation plan\n\nFirst.",
        approved_at: DateTime.utc_now()
      })

      {:ok, saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, _approved} = Pipeline.approve_fix_plan(system_scope(), run, saved.version)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=findings")

      assert has_element?(view, "#review-status[data-phase=fixing]", "Round 2 · Engineer fixing 2 findings and 1 comment")
      assert has_element?(view, "#review-item-findings[title='Findings: Round 2 running'] [data-qa=review_item_running]")

      {:ok, _blocked} = Pipeline.update_run(engineer_run, %{status: :blocked_on_input, stage_outcome: :in_progress})

      Repo.insert!(%Question{
        task_id: task.id,
        run_id: engineer_run.id,
        prompt: "CI fails on a test that came from main.\nSkip it, or fix it here?",
        status: :pending
      })

      send(view.pid, {:pipeline_changed, task.id})

      assert has_element?(view, "#review-status[data-phase=blocked]", "Round 2 · Engineer waiting on your answer")
      assert has_element?(view, "[data-qa=review_status_detail]", "CI fails on a test that came from main.")
      refute has_element?(view, "[data-qa=review_status_detail]", "Skip it")
      refute has_element?(view, "#review-item-findings [data-qa=review_item_running]")

      assert has_element?(
               view,
               "#review-item-findings[title='Findings: Round 2 · Engineer waiting on an answer'] [data-qa=review_item_waiting]"
             )

      view |> element("#review-status-open-engineer", "Answer the engineer") |> render_click()
      assert_patch(view, ~p"/tasks/#{task.id}?item=plan&agent=engineer")
      assert has_element?(view, "[data-qa='question-card'] #question-prompt", "CI fails on a test that came from main.")
    end

    test "Approve makes the plan the next round and starts the engineer on it, on a clean conversation", %{
      conn: conn,
      task: task,
      run: run,
      plan: plan
    } do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view |> element("#approve-fix-plan") |> render_click()
      refute has_element?(view, "#approve-fix-plan")
      assert %Task{stage: :engineer} = Repo.reload!(task)
      assert [%Round{number: 1, plan: ^plan, approved_at: %DateTime{}}] = Pipeline.list_rounds(task)

      expect(Tools, :start_os_process, fn spawned, ["-p", prompt | _rest] = argv ->
        assert prompt =~ plan
        refute "--resume" in argv
        {:ok, %OsProcess{run: spawned}}
      end)

      [%Oban.Job{args: args}] = all_enqueued(worker: StartEngineer)
      assert :ok = perform_job(StartEngineer, args)
    end

    test "Approve on a replaced plan is refused with the time it was replaced, and nothing starts", %{
      conn: conn,
      task: task,
      run: run,
      plan: plan
    } do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      {:ok, _replaced} = Pipeline.save_fix_plan(task, %{"plan" => plan <> " Again."})

      reject(Tools, :start_os_process, 2)
      view |> element("#approve-fix-plan") |> render_click(%{"version" => "1"})

      assert has_element?(view, "#review-error", "That fix plan was replaced at")
      assert has_element?(view, "#review-error", "Nothing started. Read the plan on screen, then start the round.")
      assert %{status: :finished} = Repo.reload!(run)
    end

    test "a second tab updates when a plan is saved, when a ruling changes and when the plan is approved", %{
      conn: conn,
      task: task,
      run: run,
      plan: plan,
      view_only: view_only
    } do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")
      {:ok, other, _html} = live(conn, ~p"/tasks/#{task.id}?item=fix_plan")

      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => plan})
      _settled = render(other)
      assert has_element?(other, "#fix-plan-sheet")

      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      Phoenix.PubSub.broadcast(Rail.PubSub, "pipeline", {:pipeline_changed, task.id})
      _settled = render(other)
      assert has_element?(other, "#approve-fix-plan")

      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), view_only, :skip)
      _settled = render(other)
      refute has_element?(other, "#approve-fix-plan")

      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), view_only, :fix)
      _settled = render(view)
      view |> element("#approve-fix-plan") |> render_click()
      _settled = render(other)
      refute has_element?(other, "#approve-fix-plan")
      assert [%Oban.Job{}] = all_enqueued(worker: StartEngineer)
    end
  end
end
