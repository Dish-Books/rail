defmodule RailWeb.Components.UpNextTest do
  use Rail.DataCase, async: true

  import Phoenix.LiveViewTest
  import RailWeb.Utils.StageLabel, only: [waiting_path: 1]

  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Schemas.IssueStage
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Roles
  alias Rail.Roles.Schemas.Role
  alias RailWeb.Components.UpNext

  setup %{project: project} do
    stub(Rail.Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)

    scratch = Path.join(System.tmp_dir!(), "up_next_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(scratch) end)

    waiting = fn stage ->
      %Run{
        id: "run_#{stage}",
        task_id: "tsk_#{stage}",
        status: :finished,
        stage_outcome: :done,
        completed_at: ~U[2026-01-01 10:00:00Z],
        questions: [],
        role: %Role{name: "#{stage} role", icon_name: "pi-robot", stage: Task.role_stage(stage)},
        task: %Task{
          id: "tsk_#{stage}",
          project_id: project.id,
          stage: stage,
          scratch_path: scratch,
          issue: %Issue{identifier: "UPN-1", title: "Invoice filters"}
        }
      }
    end

    %{waiting: waiting, scratch: scratch}
  end

  test "says nothing is waiting when nothing is" do
    assert render_component(&UpNext.up_next/1, runs: []) =~ "Nothing is waiting on you."
  end

  test "every card's action is its verb", %{waiting: waiting, project: project} do
    action = fn run ->
      (&UpNext.up_next/1)
      |> render_component(runs: [run])
      |> Floki.parse_fragment!()
      |> Floki.find("[data-qa=up-next-action]")
      |> Floki.text()
      |> String.trim()
    end

    asked = %{
      waiting.(:review)
      | status: :blocked_on_input,
        stage_outcome: :in_progress,
        questions: [%Question{status: :pending, prompt: "Which vendor field?"}]
    }

    stopped = %{waiting.(:review) | stage_outcome: :in_progress, conversation_id: "sess_up_next"}
    failed = %{stopped | error: "It went wrong"}

    assert ["Review", "Review", "Review", "Answer", "Fix", "Fix"] =
             Enum.map(
               [waiting.(:plan), waiting.(:engineer), waiting.(:review), asked, stopped, failed],
               action
             )

    planned = learnings_task(project, "UPN-2", :plan)
    put_design(planned, for(key <- ["a", "b"], do: %{key: key, title: String.upcase(key)}))
    picking = %{waiting.(:plan) | task: %{waiting.(:plan).task | id: planned.id}}

    assert "Pick" = action.(picking)

    for run <- [picking, asked, stopped, failed] do
      html = render_component(&UpNext.up_next/1, runs: [run])

      refute html =~ "Review the findings"
      refute html =~ "Answer questions"
      refute html =~ "Pick it up"
    end
  end

  test "says what is waiting to be read, however many of it there is", %{waiting: waiting} do
    for {stage, work} <- [plan: "plan", engineer: "diff", review: "findings"] do
      html = render_component(&UpNext.up_next/1, runs: [waiting.(stage)])

      assert html =~ "Waiting on you to read the #{work}."
    end
  end

  test "the longest-waiting leads and the rest follow as rows", %{waiting: waiting} do
    engineer = waiting.(:engineer)
    plan = waiting.(:plan)

    html = render_component(&UpNext.up_next/1, runs: [engineer, plan])

    assert html =~ "up-next-featured-run_engineer"
    assert html =~ "plan ready for review"
  end

  test "a task at Finalize nobody marked ready is a row whose Finalize button marks it", %{waiting: waiting} do
    finalize = %{waiting.(:finalize) | id: "run_finalize", task_id: "tsk_finalize"}
    finalize = %{finalize | task: %{finalize.task | pr_number: 151, runs: []}}
    plan = waiting.(:plan)

    html = render_component(&UpNext.up_next/1, runs: [finalize, plan])
    row = html |> Floki.parse_fragment!() |> Floki.find("#up-next-finalize-row-run_finalize")

    assert html =~ "up-next-featured-run_plan"

    assert ["/tasks/tsk_finalize"] =
             row |> Floki.find("a[title='Open UPN-1 without marking it']") |> Floki.attribute("href")

    assert Floki.text(row) =~ "review finished"

    assert [{"button", _attrs, _children} = button] = Floki.find(row, "button#up-next-finalize-run_finalize")
    assert ["mark_ready"] = Floki.attribute(button, "phx-click")
    assert ["tsk_finalize"] = Floki.attribute(button, "phx-value-task_id")
    assert ["Mark ready for a tech lead"] = Floki.attribute(button, "title")
    assert button |> Floki.text() |> String.trim() == "Finalize"

    html = render_component(&UpNext.up_next/1, runs: [finalize])
    refute html =~ "up-next-featured"
    assert html =~ "up-next-finalize-row-run_finalize"
  end

  test "a task at Finalize an agent still works on names that agent where Finalize was, and the row opens the task", %{
    waiting: waiting
  } do
    started = ~U[2026-01-01 11:00:00Z]
    demo = %Run{id: "run_demo", status: :running, started_at: started, role: %Role{name: "Demo Presenter", stage: :demo}}
    qa = %Run{id: "run_qa", status: :waiting_for_resources, started_at: ~U[2026-01-01 11:05:00Z], role: %Role{name: "QA"}}
    finalize = %{waiting.(:finalize) | id: "run_finalize", task_id: "tsk_finalize"}
    finalize = %{finalize | task: %{finalize.task | pr_number: 151, runs: [qa, demo]}}

    html = (&UpNext.up_next/1) |> render_component(runs: [waiting.(:plan), finalize]) |> Floki.parse_fragment!()

    assert [] = Floki.find(html, "button")
    assert ["/tasks/tsk_finalize"] = html |> Floki.find("a#up-next-row-run_finalize") |> Floki.attribute("href")

    assert html |> Floki.find("a#up-next-row-run_finalize #up-next-working-run_finalize") |> Floki.text() =~
             "Demo Presenter running"

    waiting_qa = %{finalize | task: %{finalize.task | runs: [%{qa | started_at: ~U[2026-01-01 10:55:00Z]}, demo]}}
    html = (&UpNext.up_next/1) |> render_component(runs: [waiting.(:plan), waiting_qa]) |> Floki.parse_fragment!()

    assert html |> Floki.find("#up-next-working-run_finalize") |> Floki.text() =~ "QA waiting for resources"
  end

  test "a task at Finalize with no pull request says so and offers no Finalize", %{waiting: waiting} do
    finalize = %{waiting.(:finalize) | id: "run_finalize", task_id: "tsk_finalize"}

    html = (&UpNext.up_next/1) |> render_component(runs: [waiting.(:plan), finalize]) |> Floki.parse_fragment!()

    assert [] = Floki.find(html, "button")
    assert ["/tasks/tsk_finalize"] = html |> Floki.find("a#up-next-row-run_finalize") |> Floki.attribute("href")
    assert html |> Floki.find("#up-next-no-pr-run_finalize") |> Floki.text() =~ "No pull request yet"
  end

  test "the featured card names the task's step, Implement for an engineer run", %{waiting: waiting} do
    for {stage, step} <- [plan: "Plan", engineer: "Implement", review: "Review"] do
      html = render_component(&UpNext.up_next/1, runs: [waiting.(stage)])
      featured = html |> Floki.parse_fragment!() |> Floki.find("[data-qa=up-next-featured]") |> Floki.text()

      assert featured =~ ~r/UPN-1 · #{step}\b/
      refute featured =~ "#{stage} role"
    end
  end

  test "a custom stage stopped with its file saved waits on approval, and without it needs a fix", %{
    project: project,
    waiting: waiting
  } do
    stages = [
      %IssueStage{stage: :plan},
      %IssueStage{stage: :engineer},
      %IssueStage{stage: :custom, name: "License check", prompt: "Check each license."},
      %IssueStage{stage: :review}
    ]

    saved = learnings_task(project, "UPN-2", :review)
    on_exit(fn -> File.rm_rf(saved.scratch_path) end)

    checking = %{
      waiting.(:custom)
      | stage_outcome: :in_progress,
        conversation_id: "sess_up_next_custom",
        role: %Role{name: "License check", icon_name: "pi-puzzle-piece", custom_stage: "License check"},
        task: %{
          saved
          | stage: :custom,
            custom_stage: "License check",
            issue: %{saved.issue | title: "Dependency updates", stages: stages}
        }
    }

    html = render_component(&UpNext.up_next/1, runs: [checking])
    assert html =~ "Needs a fix"
    assert html =~ ~r/data-qa="up-next-action".*>\s*Fix\s*</s
    assert html =~ "bg-red-500"

    put_stage_output(saved, 3, "License check", "sweet_xml 0.7.5 is AGPL-3.0.")

    html = render_component(&UpNext.up_next/1, runs: [checking])
    assert html =~ "Ready for review"
    assert html =~ ~r/data-qa="up-next-action".*>\s*Review\s*</s
    assert html =~ "Waiting on you to approve the License check file."
    assert html =~ "bg-amber-500"
    refute html =~ "bg-red-500"

    html = render_component(&UpNext.up_next/1, runs: [waiting.(:plan), checking])
    assert html =~ "License check file to approve"
  end

  test "a failed run leads with the error, and reads as a problem", %{waiting: waiting} do
    failed = %{waiting.(:engineer) | stage_outcome: :in_progress, error: "The engineer changed nothing."}

    html = render_component(&UpNext.up_next/1, runs: [failed])

    assert html =~ "Needs a fix"
    assert html =~ "The engineer changed nothing."
    assert html =~ ~r/data-qa="up-next-action".*>\s*Fix\s*</s
    assert html =~ "bg-red-500"
  end

  test "a run that stopped without concluding says how to resume it", %{waiting: waiting} do
    stopped = %{waiting.(:engineer) | stage_outcome: :in_progress, conversation_id: "sess_up_next"}

    html = render_component(&UpNext.up_next/1, runs: [stopped])

    assert html =~ "Needs a fix"
    assert html =~ "stopped before finishing. Send it a message to pick up where it left off."

    html = render_component(&UpNext.up_next/1, runs: [%{stopped | conversation_id: nil}])
    assert html =~ "stopped before finishing. Retry it to start again from its brief."
  end

  test "a stalled run in the rows says the same thing", %{waiting: waiting} do
    stalled = %{waiting.(:engineer) | stage_outcome: :in_progress, error: "It went wrong"}

    html = render_component(&UpNext.up_next/1, runs: [waiting.(:plan), stalled])

    assert html =~ "It went wrong"
    assert html =~ "Fix"
  end

  test "a blocked run leads with what it asked", %{waiting: waiting} do
    blocked = %{
      waiting.(:engineer)
      | status: :blocked_on_input,
        stage_outcome: :in_progress,
        questions: [%Question{status: :pending, prompt: "Which vendor field?"}]
    }

    assert render_component(&UpNext.up_next/1, runs: [blocked]) =~ "Which vendor field?"
  end

  test "a blocked run opens its own agent's conversation, beside the plan", %{waiting: waiting} do
    href = fn stage ->
      run = %{
        waiting.(stage)
        | status: :blocked_on_input,
          stage_outcome: :in_progress,
          questions: [%Question{status: :pending, prompt: "Which vendor field?"}]
      }

      (&UpNext.up_next/1)
      |> render_component(runs: [run])
      |> Floki.parse_fragment!()
      |> Floki.attribute("#up-next-featured-#{run.id}", "href")
    end

    assert ["/tasks/tsk_engineer?item=plan&agent=engineer"] = href.(:engineer)
    assert ["/tasks/tsk_review"] = href.(:review)
    assert ["/tasks/tsk_plan"] = href.(:plan)

    asked = %{waiting.(:engineer) | status: :blocked_on_input, stage_outcome: :in_progress}
    assert waiting_path(asked) == "/tasks/tsk_engineer?item=plan&agent=engineer"

    custom = %{
      waiting.(:custom)
      | status: :blocked_on_input,
        stage_outcome: :in_progress,
        role: %Role{name: "License check", icon_name: "pi-robot", custom_stage: "License check"},
        questions: [%Question{status: :pending, prompt: "German only?"}]
    }

    custom = %{custom | task: %{custom.task | custom_stage: "License check"}}

    assert ["/tasks/tsk_custom"] =
             (&UpNext.up_next/1)
             |> render_component(runs: [custom])
             |> Floki.parse_fragment!()
             |> Floki.attribute("#up-next-featured-#{custom.id}", "href")
  end

  test "a run whose questions are all answered is waiting to be sent", %{waiting: waiting} do
    answered = %{
      waiting.(:engineer)
      | status: :blocked_on_input,
        stage_outcome: :in_progress,
        questions: [
          %Question{status: :answered, prompt: "Which vendor field?"},
          %Question{status: :answered, prompt: "Which index?"}
        ]
    }

    html = render_component(&UpNext.up_next/1, runs: [answered, answered])

    assert html =~ "Every question is answered and ready to send."
    assert html =~ "asked 2 questions"
  end

  test "a run whose questions are all dismissed is waiting to be closed, not sent", %{waiting: waiting} do
    dismissed = %{
      waiting.(:engineer)
      | status: :blocked_on_input,
        stage_outcome: :in_progress,
        questions: [
          %Question{status: :answered, prompt: "From an earlier round", delivered_at: DateTime.utc_now()},
          %Question{status: :dismissed, prompt: "Which vendor field?"},
          %Question{status: :dismissed, prompt: "Which index?"}
        ]
    }

    html = render_component(&UpNext.up_next/1, runs: [dismissed])

    assert html =~ "Every question is dismissed. Close the round from the task."
    refute html =~ "ready to send"
  end

  test "a run that asked one thing says so in the singular", %{waiting: waiting} do
    one = %{
      waiting.(:engineer)
      | status: :blocked_on_input,
        stage_outcome: :in_progress,
        questions: [%Question{status: :answered, prompt: "Which vendor field?"}]
    }

    assert render_component(&UpNext.up_next/1, runs: [one, one]) =~ "asked a question"
  end

  test "a Review run done with its review finished is ready to merge, and opens on Review", %{
    project: project,
    waiting: waiting
  } do
    {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
    task = learnings_task(project, "UPN-2", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    {:ok, %Task{id: task_id} = task} = Pipeline.update_task(task, %{pr_url: "https://github.com/org/app/pull/12"})

    {:ok, %Run{id: run_id} = run} =
      Pipeline.create_run(%{
        task_id: task_id,
        role_id: lead.id,
        status: :finished,
        stage_outcome: :done,
        started_at: DateTime.utc_now()
      })

    {:ok, _pass} = Pipeline.save_review(task)
    shown = %{run | role: lead, task: task, questions: []}

    html = render_component(&UpNext.up_next/1, runs: [shown])

    assert html =~ "Ready for review"
    assert html =~ ~r/data-qa="up-next-action".*>\s*Review\s*</s
    refute html =~ "Ready to merge"

    {:ok, %Run{id: ^run_id}} = Pipeline.start_fix_round(system_scope(), run)
    html = render_component(&UpNext.up_next/1, runs: [shown])

    assert html =~ ~s(href="/tasks/#{task_id}?item=findings")
    assert html =~ "Ready to merge"
    assert html =~ "the pull request is waiting on you to merge it."
    assert waiting_path(shown) == "/tasks/#{task_id}?item=findings"

    html = render_component(&UpNext.up_next/1, runs: [waiting.(:engineer), shown])

    assert html =~ ~r/id="up-next-row-#{run_id}".*>\s*Ready to merge\s*</s
    assert html =~ ~s(href="/tasks/#{task_id}?item=findings")

    html = render_component(&UpNext.up_next/1, runs: [%{shown | task: %{task | pr_url: nil}}])

    assert html =~ "Ready for review"
    assert html =~ ~s(href="/tasks/#{task_id}")
    refute html =~ "?item="
  end

  test "a Review round waiting on a person reads Review with the Findings icon, however its findings are ruled", %{
    project: project,
    waiting: waiting
  } do
    {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
    task = learnings_task(project, "UPN-3", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    {:ok, %Run{id: run_id} = run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: lead.id,
        status: :finished,
        stage_outcome: :done,
        started_at: DateTime.utc_now()
      })

    {:ok, %Finding{} = nil_finding} =
      Pipeline.save_finding(task, %{
        key: "unhandled-nil",
        kind: :code,
        raised_by: :code_reviewer,
        title: "Nil is not handled",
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
      })

    {:ok, _pass} = Pipeline.save_review(task)
    shown = %{run | role: lead, task: task, questions: []}

    read = fn ->
      doc = (&UpNext.up_next/1) |> render_component(runs: [shown]) |> Floki.parse_fragment!()
      rows = (&UpNext.up_next/1) |> render_component(runs: [waiting.(:engineer), shown]) |> Floki.parse_fragment!()

      %{
        chip: doc |> Floki.find("[data-qa=up-next-chip]") |> Floki.text() |> String.trim(),
        action: doc |> Floki.find("[data-qa=up-next-action]") |> Floki.text() |> String.trim(),
        summary: doc |> Floki.find("[data-qa=up-next-summary]") |> Floki.text() |> String.trim(),
        icons:
          length(Floki.find(doc, "[data-qa=up-next-chip] .pi-list-checks, [data-qa=up-next-action] .pi-list-checks")),
        row: rows |> Floki.find("#up-next-row-#{run_id}") |> Floki.text() |> String.split() |> Enum.join(" ")
      }
    end

    waiting_reading = %{
      chip: "Ready for review",
      action: "Review",
      summary: "Waiting on you to read the findings.",
      icons: 2,
      row: "UPN-3 #{task.issue.title} · findings ready for review Review"
    }

    assert ^waiting_reading = read.()

    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), nil_finding, :fix)
    assert ^waiting_reading = read.()

    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), nil_finding, :skip)
    assert ^waiting_reading = read.()
  end

  test "only a Review round waiting on a person carries the Findings icon", %{project: project, waiting: waiting} do
    {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
    task = learnings_task(project, "UPN-4", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    {:ok, task} = Pipeline.update_task(task, %{pr_url: "https://github.com/org/app/pull/14"})

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: lead.id,
        status: :finished,
        stage_outcome: :in_progress,
        conversation_id: "sess_up_next_lead",
        started_at: DateTime.utc_now()
      })

    {:ok, _pass} = Pipeline.save_review(task)
    stopped = %{run | role: lead, task: task, questions: []}

    read = fn shown ->
      doc = (&UpNext.up_next/1) |> render_component(runs: [shown]) |> Floki.parse_fragment!()

      {doc |> Floki.find("[data-qa=up-next-chip]") |> Floki.text() |> String.trim(),
       doc |> Floki.find("[data-qa=up-next-action]") |> Floki.text() |> String.trim(),
       doc |> Floki.find("[data-qa=up-next-summary]") |> Floki.text() |> String.trim(),
       Floki.find(doc, ".pi-list-checks")}
    end

    assert {"Needs a fix", "Fix", "Review lead stopped before finishing. Send it a message to pick up where it left off.",
            []} = read.(%{stopped | role: %{lead | name: "Review lead"}})

    assert {"Needs a fix", "Fix", "The Review lead did not save its review.", []} =
             read.(%{stopped | error: "The Review lead did not save its review."})

    assert {"Needs an answer", "Answer", "Which vendor field?", []} =
             read.(%{
               stopped
               | status: :blocked_on_input,
                 questions: [%Question{status: :pending, prompt: "Which vendor field?"}]
             })

    assert {"Ready for review", "Review", "Waiting on you to read the diff.", []} = read.(waiting.(:engineer))

    {:ok, _finished} = Pipeline.start_fix_round(system_scope(), run)

    assert {"Ready to merge", "Ready to merge", _merge, []} =
             read.(%{Repo.reload!(run) | role: lead, task: task, questions: []})
  end

  test "a Plan run with options and no pick asks for the pick, as a card and as a row", %{
    waiting: waiting,
    project: project
  } do
    planned = learnings_task(project, "UPN-3", :plan)
    put_design(planned, for(key <- ["a", "b", "c"], do: %{key: key, title: String.upcase(key)}))
    picking = %{waiting.(:plan) | task: %{waiting.(:plan).task | id: planned.id}}

    html = render_component(&UpNext.up_next/1, runs: [picking])
    assert html =~ "Waiting on you to pick a design."
    assert html =~ ~r/data-qa="up-next-action".*>\s*Pick\s*</s

    html = render_component(&UpNext.up_next/1, runs: [waiting.(:engineer), picking])
    assert html =~ ~r/id="up-next-row-run_plan".*pick a design.*>\s*Pick\s*</s
  end

  test "a Review run whose fix plan waits, out of date included, asks for its approval and opens the plan, also at Finalize",
       %{project: project, waiting: waiting} do
    saved = learnings_task(project, "UPN-1", :review)
    on_exit(fn -> File.rm_rf(saved.scratch_path) end)
    sent = %{round: 1, findings: [], comments: [%{number: 1, kind: "diff", text: "Why?"}]}

    for stage <- [:review, :finalize] do
      run = %{waiting.(stage) | role_id: "rol_lead", task: %{saved | stage: stage}}
      href = "/tasks/tsk_#{stage}?item=fix_plan"

      put_fix_plan(saved, Map.merge(sent, %{plan: "p", covered_comments: 1}))

      card = (&UpNext.up_next/1) |> render_component(runs: [run]) |> Floki.parse_fragment!()
      assert [^href] = card |> Floki.find("[data-qa=up-next-featured]") |> Floki.attribute("href")
      assert card |> Floki.find("[data-qa=up-next-summary]") |> Floki.text() =~ "Waiting on you to approve the fix plan."
      assert card |> Floki.find("[data-qa=up-next-action]") |> Floki.text() |> String.trim() == "Review"

      other = %{waiting.(:plan) | id: "run_first", completed_at: ~U[2025-12-31 10:00:00Z]}
      out_of_date = Map.merge(sent, %{plan: "p", covered_comments: 1, covered_keys: ["gone"], findings: [%{key: "gone"}]})
      put_fix_plan(saved, out_of_date)

      row =
        (&UpNext.up_next/1)
        |> render_component(runs: [other, run])
        |> Floki.parse_fragment!()
        |> Floki.find("[data-qa=up-next-row]")

      assert Floki.text(row) =~ "fix plan to approve"
      assert Floki.text(row) =~ "Review"
      assert [^href] = Floki.attribute(row, "href")
      assert waiting_path(run) == href
    end
  end

  test "no other row has a button", %{project: project, waiting: waiting} do
    asked = %{
      waiting.(:review)
      | id: "run_asked",
        status: :blocked_on_input,
        stage_outcome: :in_progress,
        questions: [%Question{status: :pending, prompt: "Which vendor field?"}]
    }

    failed = %{waiting.(:engineer) | id: "run_failed", stage_outcome: :in_progress, error: "It went wrong"}
    rows = [waiting.(:plan), waiting.(:plan), waiting.(:engineer), asked, failed]
    rows = Enum.with_index(rows, &%{&1 | id: "#{&1.id}_#{&2}"})

    html = (&UpNext.up_next/1) |> render_component(runs: rows) |> Floki.parse_fragment!()
    assert [] = Floki.find(html, "button")
    assert 4 = html |> Floki.find("a[data-qa=up-next-row]") |> length()

    saved = %{learnings_task(project, "UPN-1", :finalize) | pr_number: 151}
    on_exit(fn -> File.rm_rf(saved.scratch_path) end)
    lead = %{waiting.(:finalize) | role_id: "rol_lead", task: saved}
    put_fix_plan(saved, %{round: 1, findings: [], comments: [], plan: "p", covered_comments: 0})

    html = (&UpNext.up_next/1) |> render_component(runs: [waiting.(:plan), lead]) |> Floki.parse_fragment!()
    assert [] = Floki.find(html, "button")

    assert ["/tasks/tsk_finalize?item=fix_plan"] =
             html |> Floki.find("#up-next-row-run_finalize") |> Floki.attribute("href")

    writing = %{round: 1, findings: [], comments: []}

    revising = %{
      round: 1,
      findings: [],
      comments: [%{number: 1, kind: "diff", text: "Why?"}],
      plan: "p",
      covered_comments: 0
    }

    for unsettled <- [writing, revising] do
      put_fix_plan(saved, unsettled)
      html = (&UpNext.up_next/1) |> render_component(runs: [waiting.(:plan), lead]) |> Floki.parse_fragment!()

      assert [] = Floki.find(html, "button")
      assert ["/tasks/tsk_finalize"] = html |> Floki.find("a#up-next-row-run_finalize") |> Floki.attribute("href")
      assert html |> Floki.find("a#up-next-row-run_finalize") |> Floki.text() =~ "Finalize"
    end
  end

  test "a refused Finalize says why above the rows, with a way to connect GitHub when that is why", %{waiting: waiting} do
    line = fn reason ->
      (&UpNext.up_next/1)
      |> render_component(runs: [waiting.(:finalize)], refusal: %{identifier: "UPN-1", reason: reason})
      |> Floki.parse_fragment!()
      |> Floki.find("#up-next-error[role=alert]")
    end

    assert [] =
             (&UpNext.up_next/1) |> render_component(runs: []) |> Floki.parse_fragment!() |> Floki.find("#up-next-error")

    for {reason, said} <- [
          stage_running: "UPN-1 is not marked ready. An agent is working on it again.",
          fix_plan_waiting: "UPN-1 is not marked ready. Its fix plan waits on approval.",
          no_pull_request: "UPN-1 is not marked ready. It has no pull request yet.",
          not_found: "UPN-1 is not marked ready. It is not in a project you can open.",
          invalid_stage: "UPN-1 is not marked ready. It is at Merged."
        ] do
      error = line.(if reason == :invalid_stage, do: {:invalid_stage, :merged}, else: reason)
      assert error |> Floki.text() |> String.split() |> Enum.join(" ") == said
      assert [] = Floki.find(error, "a")
    end

    error = line.(:github_not_linked)

    assert error |> Floki.text() |> String.split() |> Enum.join(" ") ==
             "Connect GitHub to mark a task ready. Connected accounts"

    assert ["/settings/connected-accounts"] = error |> Floki.find("a") |> Floki.attribute("href")
  end
end
