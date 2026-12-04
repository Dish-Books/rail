defmodule Rail.Learnings.Actions.RecordCorrectionsTest do
  use Rail.DataCase, async: true

  alias Rail.Learnings
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Learnings.Schemas.Observation
  alias Rail.Pipeline.Schemas.DiffComment
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.FindingComment
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.PlanCommentCapture
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.ScreenComment
  alias Rail.Users

  setup %{project: project} do
    id = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "rc-1-#{id}",
        login: "dana-#{id}",
        name: "Dana",
        email: "dana-#{id}@rc.example"
      })

    task = learnings_task(project, "COR-1")

    records = [
      %DiffComment{
        id: "dcm_rc_1",
        user_id: user.id,
        path: "lib/rail/a.ex",
        line_text: "Repo.insert!(row)",
        context_text: "  + rows = build()\n> + Repo.insert!(row)",
        body: "Use the factory here"
      },
      %Finding{
        id: "fnd_rc_1",
        kind: :code,
        decided_by_id: user.id,
        title: "Nil is not handled",
        problem: "It assumes a map.",
        fix: "Guard the nil in the action.",
        rule: "Match nil before reading the map.",
        file: "lib/a.ex"
      },
      %Finding{
        id: "fnd_rc_2",
        kind: :screen,
        decided_by_id: user.id,
        title: "The total is unrounded",
        problem: "Every bill shows $1234.5.",
        fix: "Round the total to cents."
      },
      %Question{
        id: "qst_rc_1",
        answered_by_id: user.id,
        prompt: "Indigo or blue?",
        answer: "Blue, to match the review tab.",
        status: :answered
      }
    ]

    %{task: task, records: records, user_id: user.id}
  end

  test "each correction becomes one sighting for the curator and no rule", %{
    project: project,
    task: %{project_id: project_id} = task,
    records: records,
    user_id: user_id
  } do
    Phoenix.PubSub.subscribe(Rail.PubSub, "learnings")

    assert {:ok,
            [
              %Observation{
                source_kind: :diff_comment,
                source_id: "dcm_rc_1",
                actor_id: ^user_id,
                text: "Use the factory here",
                excerpt: "  + rows = build()\n> + Repo.insert!(row)",
                learning_id: nil
              },
              %Observation{source_kind: :review_finding, text: "Nil is not handled", excerpt: "It assumes a map."},
              %Observation{source_kind: :qa_finding, excerpt: "Every bill shows $1234.5."},
              %Observation{source_kind: :answer, text: "Indigo or blue?", excerpt: "Blue, to match the review tab."}
            ]} = Learnings.record_corrections(task, records)

    assert [] = Repo.all(from l in Learning, where: l.project_id == ^project.id)
    assert_received {:learnings_changed, ^project_id}
  end

  test "recording the same batch twice adds nothing", %{task: task, records: records} do
    {:ok, _first} = Learnings.record_corrections(task, records)

    assert {:ok, []} = Learnings.record_corrections(task, records)
    assert 4 == Repo.aggregate(from(o in Observation, where: o.task_id == ^task.id), :count)
  end

  test "a comment of pictures alone is left out", %{task: task} do
    assert {:ok, []} = Learnings.record_corrections(task, [%DiffComment{id: "dcm_rc_bare", path: "a.ex", body: ""}])
  end

  test "a design comment keeps its element's capture and quotes no more than the start of its HTML", %{
    task: %{id: task_id} = task,
    user_id: user_id
  } do
    html = ~s(<h2 id="needs">Needs you <span>3</span></h2>) <> String.duplicate("x", 2_500)

    comment = %PlanComment{
      id: "pcm_rc_1",
      target: :design,
      user_id: user_id,
      option_key: "waiting-lanes",
      selector: "#needs",
      element_text: "Needs you 3",
      element_tag: "h2",
      body: "Say how long the oldest one has waited.",
      capture: %PlanCommentCapture{html: html, width: 180, height: 22}
    }

    excerpt =
      "```html\n" <>
        String.slice(html, 0, 2_000) <> "\n<!-- Rail cut the element's HTML here, at 2,000 characters. -->\n```"

    assert {:ok,
            [
              %Observation{
                source_kind: :design_comment,
                source_id: "pcm_rc_1",
                actor_id: ^user_id,
                task_id: ^task_id,
                text: "Say how long the oldest one has waited.",
                excerpt: ^excerpt,
                capture: %{"html" => ^html, "width" => 180, "height" => 22}
              }
            ]} = Learnings.record_corrections(task, [comment])

    short = %{comment | id: "pcm_rc_2", capture: %PlanCommentCapture{html: "<span></span>", width: 10, height: 10}}

    assert {:ok, [%Observation{excerpt: "```html\n<span></span>\n```"}]} =
             Learnings.record_corrections(task, [short])
  end

  test "a ticket, plan and next round's plan comment each quote their line", %{
    task: task,
    user_id: user_id
  } do
    ticket = %PlanComment{
      id: "pcm_rc_ticket",
      target: :ticket,
      user_id: user_id,
      element_kind: :list_item,
      element_label: "Criterion 2",
      element_occurrence: 1,
      element_text: "A page that never goes idle starts recording after 10 seconds.",
      body: "Make it 5 seconds."
    }

    plan = %{ticket | id: "pcm_rc_plan", target: :plan, element_text: "lib/rail/qa/actions/start_recording.ex"}
    fix_plan = %{ticket | id: "pcm_rc_fix_plan", target: :fix_plan, element_text: "Guard it at the caller."}

    assert {:ok,
            [
              %Observation{
                source_kind: :ticket_comment,
                source_id: "pcm_rc_ticket",
                actor_id: ^user_id,
                text: "Make it 5 seconds.",
                excerpt: "A page that never goes idle starts recording after 10 seconds."
              },
              %Observation{source_kind: :plan_comment, excerpt: "lib/rail/qa/actions/start_recording.ex"},
              %Observation{source_kind: :plan_comment, excerpt: "Guard it at the caller."}
            ]} = Learnings.record_corrections(task, [ticket, plan, fix_plan])
  end

  test "a diff comment saved before blocks were kept is quoted by its line", %{task: task} do
    comment = %DiffComment{id: "dcm_rc_old", path: "a.ex", line_text: "old line", context_text: "", body: "Rename it"}

    assert {:ok, [%Observation{excerpt: "old line"}]} = Learnings.record_corrections(task, [comment])
  end

  test "a screen comment names its state, and the commit it was shot on when there is one", %{
    task: task,
    user_id: user_id
  } do
    comment = %ScreenComment{
      id: "scm_rc_1",
      user_id: user_id,
      key: "file-list",
      label: "File list after Send",
      commit: "e52a0bd91",
      body: "Keep the count on one line."
    }

    assert {:ok,
            [
              %Observation{
                source_kind: :screen_comment,
                actor_id: ^user_id,
                text: "Keep the count on one line.",
                excerpt: "File list after Send (file-list), shot on e52a0bd"
              }
            ]} = Learnings.record_corrections(task, [comment])

    assert {:ok, []} = Learnings.record_corrections(task, [%{comment | commit: nil}])

    assert {:ok, [%Observation{excerpt: "Toolbar (toolbar)"}]} =
             Learnings.record_corrections(task, [
               %ScreenComment{id: "scm_rc_2", key: "toolbar", label: "Toolbar", body: "Fold it."}
             ])
  end

  test "a finding comment quotes the piece it is on", %{task: task, user_id: user_id} do
    comment = %FindingComment{
      id: "fcm_rc_1",
      user_id: user_id,
      finding: %Finding{title: "Send stays enabled", raised_by: :code_reviewer},
      piece: :where,
      label: "Where",
      quote: "Engineer tab\n1. Click Send",
      body: "It is the Review tray too."
    }

    assert {:ok,
            [
              %Observation{
                source_kind: :finding_comment,
                actor_id: ^user_id,
                text: "It is the Review tray too.",
                excerpt: "Engineer tab\n1. Click Send"
              }
            ]} = Learnings.record_corrections(task, [comment])
  end

  test "an answer taken from the past answer Rail suggested is a sighting of that rule, and a changed one is not", %{
    project: project,
    task: task,
    records: records
  } do
    %Learning{id: past_id} = learn_correction(task, List.last(records))
    later = learnings_task(project, "COR-2")

    taken = %Question{
      id: "qst_rc_2",
      prompt: "Blue or indigo?",
      answer: "Blue, to match the review tab.",
      status: :answered,
      suggested_learning_id: past_id
    }

    rewritten = %{taken | id: "qst_rc_3", answer: "Indigo."}

    assert {:ok, [%Observation{learning_id: ^past_id}, %Observation{learning_id: nil}]} =
             Learnings.record_corrections(later, [taken, rewritten])
  end

  test "Use this answer on a rule a person reworded is a sighting of that rule", %{
    project: project,
    task: task,
    records: records
  } do
    %Learning{id: past_id} = past = learn_correction(task, List.last(records))
    {:ok, _edited} = Learnings.update_learning(system_scope(), past, %{rule: "Blue, as the review tab is."})
    later = learnings_task(project, "COR-3")

    taken = %Question{
      id: "qst_rc_4",
      prompt: "Blue or indigo?",
      answer: "Blue, as the review tab is.",
      status: :answered,
      suggested_learning_id: past_id
    }

    assert {:ok, [%Observation{learning_id: ^past_id}]} = Learnings.record_corrections(later, [taken])
  end

  test "a Fix on a finding raised from a rule counts against that rule", %{
    project: project,
    task: task,
    user_id: user_id
  } do
    %{id: rule_id} = learning(project, %{rule: "Amber is for warnings only", kind: :design})

    finding = %Finding{
      id: "fnd_rc_rule",
      kind: :code,
      decided_by_id: user_id,
      title: "Comment body uses amber for ordinary text",
      rule_id: rule_id
    }

    assert {:ok, [%Observation{source_kind: :review_finding, learning_id: ^rule_id}]} =
             Learnings.record_corrections(task, [finding])

    assert [%Learning{id: ^rule_id}] = Repo.all(from l in Learning, where: l.project_id == ^project.id)
  end
end
