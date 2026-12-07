defmodule Rail.Pipeline.Schemas.FindingTest do
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.FindingEvidence
  alias Rail.Pipeline.Schemas.FindingNote
  alias Rail.Pipeline.Schemas.FindingPlace
  alias Rail.Pipeline.Schemas.Task

  setup do
    %{
      attrs: %{
        "key" => "unhandled-nil",
        "kind" => "code",
        "raised_by" => "code_reviewer",
        "title" => "Nil is not handled",
        "problem" => "A task with no worktree crashes the page.",
        "file" => "lib/a.ex",
        "line" => 3,
        "end_line" => 9,
        "fix" => "Guard the nil in the action.",
        "why" => "It crashes for everyone who opens the task.",
        "rule" => "Every caller handles a missing worktree.",
        "severity" => "major",
        "recommendation" => "fix",
        "places" => [%{"file" => "lib/a.ex", "line" => 3, "label" => "handle/1"}],
        "evidence" => [%{"name" => "The clause", "kind" => "code", "file" => "lib/a.ex", "line" => 3}]
      }
    }
  end

  test "a finding with everything it says is valid, and Where reads as its range", %{attrs: attrs} do
    changeset = Finding.raise_changeset(%Finding{}, attrs)

    assert changeset.valid?

    assert %Finding{places: [%FindingPlace{label: "handle/1"}], evidence: [%FindingEvidence{kind: :code}]} =
             finding = Ecto.Changeset.apply_changes(changeset)

    assert Finding.where(finding) == "lib/a.ex:3-9"
  end

  test "the lead can recommend New issue, naming the change the ticket makes", %{attrs: attrs} do
    title = "A task with no worktree opens with its checkout missing"

    assert %{valid?: true, changes: %{recommendation: :new_issue, issue_title: ^title}} =
             Finding.raise_changeset(
               %Finding{},
               Map.merge(attrs, %{"recommendation" => "new_issue", "issue_title" => title})
             )
  end

  test "New issue is refused without the title of the ticket it files", %{attrs: attrs} do
    assert %{issue_title: ["is required to recommend New issue: the change to make, as the title of the ticket it files"]} =
             errors_on(Finding.raise_changeset(%Finding{}, %{attrs | "recommendation" => "new_issue"}))
  end

  test "a finding with no evidence and no place is refused naming both", %{attrs: attrs} do
    changeset = Finding.raise_changeset(%Finding{}, %{attrs | "evidence" => [], "places" => []})

    assert %{
             evidence: ["needs at least one highlighted code range, screenshot, file or note"],
             places: ["needs every place the rule applies, at least one"]
           } = errors_on(changeset)
  end

  test "every field is held to its limit", %{attrs: attrs} do
    long = %{
      "title" => String.duplicate("t", 91),
      "issue_title" => String.duplicate("i", 91),
      "problem" => String.duplicate("p", 501),
      "fix" => String.duplicate("f", 301),
      "why" => String.duplicate("w", 201),
      "rule" => String.duplicate("r", 161)
    }

    assert %{
             title: ["should be at most 90 character(s)"],
             issue_title: ["should be at most 90 character(s)"],
             problem: ["should be at most 500 character(s)"],
             fix: ["should be at most 300 character(s)"],
             why: ["should be at most 200 character(s)"],
             rule: ["should be at most 160 character(s)"]
           } = errors_on(Finding.raise_changeset(%Finding{}, Map.merge(attrs, long)))
  end

  test "a finding holding tool-call markup is refused", %{attrs: attrs} do
    changeset = Finding.raise_changeset(%Finding{}, %{attrs | "fix" => ~s(Guard it <invoke name="save_finding">)})

    assert %{fix: ["holds tool-call markup; write it as plain text"]} = errors_on(changeset)
  end

  test "a place or a piece of evidence holding tool-call markup is refused", %{attrs: attrs} do
    changeset =
      Finding.raise_changeset(%Finding{}, %{
        attrs
        | "places" => [%{"file" => "lib/a.ex", "label" => "</parameter>"}],
          "evidence" => [%{"name" => "log", "kind" => "note", "text" => "<function_calls>"}]
      })

    assert %{places: [%{label: ["holds tool-call markup"]}], evidence: [%{text: ["holds tool-call markup"]}]} =
             errors_on(changeset)
  end

  test "a code finding needs its line, and a screen finding its screen and steps", %{attrs: attrs} do
    assert %{file: ["a code finding's Where is the `file` and `line` it is in"]} =
             errors_on(Finding.raise_changeset(%Finding{}, Map.delete(attrs, "line")))

    screen = Map.merge(attrs, %{"kind" => "screen", "file" => nil, "screen" => "Engineer tab", "steps" => []})

    assert %{screen: ["a screen finding's Where is the `screen` and the `steps` to it"]} =
             errors_on(Finding.raise_changeset(%Finding{}, screen))

    assert %{screen: ["a screen finding's Where is the `screen` and the `steps` to it"]} =
             errors_on(Finding.raise_changeset(%Finding{}, %{screen | "steps" => nil}))

    assert Finding.raise_changeset(%Finding{}, %{screen | "steps" => ["Open the task"]}).valid?
  end

  test "null steps read as no steps on a finding and its places, and its issue is written from them", %{attrs: attrs} do
    places = [
      %{"file" => "lib/a.ex", "line" => 3, "steps" => nil},
      %{"screen" => "Issues page", "label" => "The sort menu", "steps" => nil}
    ]

    changeset = Finding.raise_changeset(%Finding{}, Map.merge(attrs, %{"steps" => nil, "places" => places}))

    assert %{valid?: true} = changeset

    assert %Finding{steps: [], places: [%FindingPlace{steps: []}, %FindingPlace{steps: []}]} =
             finding = Ecto.Changeset.apply_changes(changeset)

    task = %Task{issue: %Issue{identifier: "RAIL-131", url: "https://linear.app/x/issue/RAIL-131"}}

    assert %{description: description} = Finding.calculate_issue(finding, task)
    assert description =~ "Applies in 2 places:\n\n1. `lib/a.ex:3`\n2. Issues page, The sort menu\n\n**Fix.**"
  end

  test "evidence and places stay inside their roots", %{attrs: attrs} do
    changeset =
      Finding.raise_changeset(%Finding{}, %{
        attrs
        | "places" => [%{"file" => "../outside.ex"}, %{"label" => "nowhere"}],
          "evidence" => [
            %{"name" => "secrets", "kind" => "log", "path" => "../../etc/passwd"},
            %{"name" => "range", "kind" => "code", "file" => "/etc/passwd", "line" => 1},
            %{"name" => "nothing", "kind" => "log"},
            %{"name" => "no line", "kind" => "code", "file" => "lib/a.ex"}
          ]
      })

    assert %{
             places: [
               %{file: ["is a path relative to the checkout's root, never climbing out with `..`"]},
               %{file: ["a place is a `file` with its lines or a `screen` with its steps"]}
             ],
             evidence: [
               %{path: [_format_or_climb | _rest]},
               %{file: ["is a path relative to the checkout's root, never climbing out with `..`"]},
               %{path: ["evidence needs a file or some text"]},
               %{file: ["code evidence needs the `file` and `line` it highlights"]}
             ]
           } = errors_on(changeset)
  end

  test "a note is appended with its status, and a note over 300 characters or holding markup is refused" do
    finding = %Finding{notes: [%FindingNote{round: 1, kind: :raised, at: DateTime.utc_now()}]}
    note = %{round: 2, kind: :pass, at: DateTime.utc_now(), status: :not_fixed, text: "Still fails on Send."}

    assert %Finding{status: :not_fixed, notes: [%FindingNote{kind: :raised}, %FindingNote{kind: :pass, round: 2}]} =
             finding |> Finding.note_changeset(%{status: :not_fixed, note: note}) |> Ecto.Changeset.apply_changes()

    assert %{note: ["should be at most 300 character(s)"]} =
             errors_on(Finding.note_changeset(finding, %{note: %{note | text: String.duplicate("n", 301)}}))

    assert %{note: ["holds tool-call markup; write it as plain text"]} =
             errors_on(Finding.note_changeset(finding, %{note: %{note | text: "<tool_use>"}}))
  end

  test "a Fix finding a pass found still failing stays outstanding and asks for no new ruling" do
    still_failing = %Finding{decision: :fix, status: :not_fixed}

    assert Finding.outstanding?(still_failing)
    refute Finding.undecided?(still_failing)
    assert Finding.state(still_failing) == :not_fixed
  end

  test "each ruling and status reads as one state" do
    assert Finding.state(%Finding{status: :fixed, decision: :fix}) == :fixed
    assert Finding.state(%Finding{decision: :skip}) == :dismissed
    assert Finding.state(%Finding{suppressed_by_id: "lrn_1"}) == :suppressed
    assert Finding.state(%Finding{}) == :undecided
    assert Finding.state(%Finding{decision: :fix}) == :to_fix
    assert Finding.state(%Finding{decision: :new_issue}) == :new_issue
    assert Finding.state(%Finding{decision: :new_issue, issue_id: "iss_1"}) == :new_issue

    assert Finding.undecided?(%Finding{})
    refute Finding.undecided?(%Finding{suppressed_by_id: "lrn_1"})
    refute Finding.undecided?(%Finding{status: :fixed})
    refute Finding.outstanding?(%Finding{status: :fixed, decision: :fix})
    refute Finding.outstanding?(%Finding{decision: :skip})
    refute Finding.outstanding?(%Finding{decision: :new_issue})
    refute Finding.undecided?(%Finding{decision: :new_issue})
    assert Finding.suppressed?(%Finding{suppressed_by_id: "lrn_1"})
    refute Finding.suppressed?(%Finding{suppressed_by_id: "lrn_1", decision: :fix})
    refute Finding.suppressed?(%Finding{suppressed_by_id: "lrn_1", status: :fixed})
  end

  test "a finding ruled New issue awaits its issue until it is filed" do
    assert Finding.awaiting_issue?(%Finding{decision: :new_issue})
    refute Finding.awaiting_issue?(%Finding{decision: :new_issue, issue_id: "iss_1"})
    refute Finding.awaiting_issue?(%Finding{decision: :new_issue, status: :fixed})
    refute Finding.awaiting_issue?(%Finding{decision: :skip})
    refute Finding.awaiting_issue?(%Finding{})
  end

  test "a finding recommended New issue goes to no round, files nothing and still waits on a ruling" do
    recommended = %Finding{recommendation: :new_issue}

    refute Finding.outstanding?(recommended)
    refute Finding.awaiting_issue?(recommended)
    assert Finding.undecided?(recommended)
  end

  test "a finding previews its issue while ruled New issue and unfiled, or recommended so and unruled" do
    assert Finding.previews_issue?(%Finding{recommendation: :new_issue})
    assert Finding.previews_issue?(%Finding{recommendation: :fix, decision: :new_issue})

    refute Finding.previews_issue?(%Finding{recommendation: :fix})
    refute Finding.previews_issue?(%Finding{recommendation: :new_issue, decision: :fix})
    refute Finding.previews_issue?(%Finding{recommendation: :new_issue, decision: :skip})
    refute Finding.previews_issue?(%Finding{recommendation: :new_issue, decision: :new_issue, issue_id: "iss_1"})
    refute Finding.previews_issue?(%Finding{recommendation: :new_issue, suppressed_by_id: "lrn_1"})
    refute Finding.previews_issue?(%Finding{recommendation: :new_issue, status: :fixed})
  end

  test "a recommendation and its Why read by what the lead advised" do
    assert Finding.recommendation_label(%Finding{recommendation: :fix}) == "Fix"
    assert Finding.recommendation_label(%Finding{recommendation: :skip}) == "Don't fix"
    assert Finding.recommendation_label(%Finding{recommendation: :new_issue}) == "New issue"
    assert Finding.why_label(%Finding{recommendation: :fix}) == "Why fix"
    assert Finding.why_label(%Finding{recommendation: :skip}) == "Why skip"
    assert Finding.why_label(%Finding{recommendation: :new_issue}) == "Why new issue"
  end

  test "the issue a finding is filed as carries what it says and links back to the task and its pull request" do
    task = %Task{
      issue: %Issue{identifier: "RAIL-131", url: "https://linear.app/x/issue/RAIL-131"},
      pr_number: 219,
      pr_url: "https://github.com/x/rail/pull/219"
    }

    finding = %Finding{
      kind: :code,
      title: "Issues page re-sorts after every sync",
      problem: "The sort resets.",
      file: "lib/rail_web/live/issues_live.ex",
      line: 214,
      end_line: 226,
      fix: "Reload with the sort in the filters.",
      why: "It predates this branch.",
      severity: :blocker
    }

    expected =
      Enum.join(
        [
          "**Problem.** The sort resets.",
          "**Where.** `lib/rail_web/live/issues_live.ex:214-226`",
          "**Fix.** Reload with the sort in the filters.",
          "**Why.** It predates this branch.",
          "Raised in Review of [RAIL-131](https://linear.app/x/issue/RAIL-131) · [PR #219](https://github.com/x/rail/pull/219)"
        ],
        "\n\n"
      )

    assert %{title: "Issues page re-sorts after every sync", priority: :high, description: ^expected} =
             Finding.calculate_issue(finding, task)

    screen = %{
      finding
      | kind: :screen,
        file: nil,
        screen: "Task page, header",
        steps: ["Open a task", "Narrow to 1280px"]
    }

    assert %{priority: :medium, description: description} =
             Finding.calculate_issue(%{screen | severity: :major}, %{task | pr_url: nil})

    assert description =~ "**Where.** Task page, header\n\n1. Open a task\n2. Narrow to 1280px"
    assert description =~ ~r/Raised in Review of \[RAIL-131\]\([^)]+\)\z/
    assert %{priority: :low} = Finding.calculate_issue(%{finding | severity: :minor}, task)
    assert %{priority: :low} = Finding.calculate_issue(%{finding | severity: :nit}, task)

    assert %{title: "The Issues page keeps its sort through a sync"} =
             Finding.calculate_issue(%{finding | issue_title: "The Issues page keeps its sort through a sync"}, task)
  end

  test "the issue of a finding with several places numbers each after its Where, and one with a single place does not" do
    task = %Task{issue: %Issue{identifier: "RAIL-131", url: "https://linear.app/x/issue/RAIL-131"}}

    finding = %Finding{
      kind: :code,
      problem: "The sort resets.",
      file: "lib/rail_web/live/issues_live.ex",
      line: 214,
      fix: "Reload with the sort in the filters.",
      why: "It predates this branch.",
      severity: :minor,
      places: [
        %FindingPlace{file: "lib/rail_web/live/issues_live.ex", line: 214, end_line: 226, label: "handle_info/2"},
        %FindingPlace{file: "lib/rail/issues/list_issues.ex", line: 9},
        %FindingPlace{screen: "Issues page", label: "The sort menu", steps: ["Sort by priority", "Wait for a sync"]}
      ]
    }

    assert %{description: description} = Finding.calculate_issue(finding, task)

    assert description =~
             """
             **Where.** `lib/rail_web/live/issues_live.ex:214`

             Applies in 3 places:

             1. `lib/rail_web/live/issues_live.ex:214-226`, handle_info/2
             2. `lib/rail/issues/list_issues.ex:9`
             3. Issues page, The sort menu
                 1. Sort by priority
                 2. Wait for a sync

             **Fix.** Reload with the sort in the filters.
             """

    assert %{description: single} = Finding.calculate_issue(%{finding | places: Enum.take(finding.places, 1)}, task)
    assert single =~ "**Where.** `lib/rail_web/live/issues_live.ex:214`\n\n**Fix.**"
  end

  test "a place reads covered or left by the latest fix, and neither before any fix" do
    left = %FindingPlace{file: "lib/a.ex", line: 3, left_reason: "Generated."}
    covered = %FindingPlace{file: "lib/b.ex", line: 9}
    at = DateTime.utc_now()

    untouched = %Finding{places: [left, covered], notes: [%FindingNote{kind: :raised, round: 1, at: at}]}
    assert Finding.calculate_place_fix(untouched, left) == nil
    assert Finding.calculate_place_fix(untouched, covered) == nil

    fixed = %{
      untouched
      | notes: [
          %FindingNote{kind: :fix, round: 1, at: at},
          %FindingNote{kind: :pass, round: 2, at: at},
          %FindingNote{kind: :fix, round: 2, at: at}
        ]
    }

    assert Finding.calculate_place_fix(fixed, left) == {:left, 2}
    assert Finding.calculate_place_fix(fixed, covered) == {:covered, 2}
  end

  test "a finding is where its code is, or the screen it was seen on" do
    assert Finding.where(%Finding{file: "lib/a.ex", line: 3}) == "lib/a.ex:3"
    assert Finding.where(%Finding{file: "lib/a.ex"}) == "lib/a.ex"
    assert Finding.where(%Finding{screen: "Engineer tab"}) == "Engineer tab"
    assert FindingPlace.describe(%FindingPlace{screen: "Engineer tab"}) == "Engineer tab"
  end

  test "a ruling is the human's, with who made it" do
    assert %{changes: %{decision: :skip, decided_by_id: "usr_1"}} =
             Finding.decision_changeset(%Finding{}, :skip, "usr_1")

    assert %{changes: %{decision: :new_issue}} = Finding.decision_changeset(%Finding{}, :new_issue, "usr_1")
  end

  test "evidence paths and pictures are read by name" do
    assert FindingEvidence.confined?("evidence/a~b.jpg")
    refute FindingEvidence.confined?("../a.jpg")
    assert FindingEvidence.picture?("evidence/a.PNG")
    refute FindingEvidence.picture?("evidence/a.log")
  end

  test "the lists a reader groups and labels by" do
    assert Finding.severities() == [:blocker, :major, :minor, :nit]
    assert Finding.kinds() == [:code, :screen]
    assert Finding.raised_by() == [:code_reviewer, :explorer, :review_lead, :coderabbit]
    assert Enum.map(Finding.severities(), &Finding.severity_label/1) == ["Blocker", "Major", "Minor", "Nit"]
    refute Finding.markup?(nil)
  end
end
