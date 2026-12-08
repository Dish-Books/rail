defmodule Rail.Pipeline.Actions.SaveFindingTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.FindingEvidence
  alias Rail.Pipeline.Schemas.FindingNote
  alias Rail.Tools

  setup %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Save Finding"})

    {:ok, task} = Pipeline.create_task(issue, :review)
    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: worktree})
    head = String.duplicate("a", 40)
    stub(Git, :branch_fingerprint, fn _path -> %{head_sha: head, dirty_digest: "clean"} end)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task.id}")
    stub(Tools, :get_sandbox_file, fn _task, path -> File.read(path) end)

    %{
      task: task,
      bucket: stub_bucket(),
      qa: Path.join(task.scratch_path, "qa"),
      head: head,
      attrs: %{
        "key" => "send-twice",
        "kind" => "screen",
        "raised_by" => "explorer",
        "title" => "Send stays enabled while a round is on its way",
        "problem" => "A second click sends the same comments twice.",
        "screen" => "Engineer tab, Diff toolbar",
        "steps" => ["Comment on 2 lines", "Click Send", "Click it again"],
        "check" => "send-once",
        "fix" => "Disable Send from the click until the server answers.",
        "why" => "Two runs for one round.",
        "rule" => "A round is sent once, however many times Send is pressed.",
        "severity" => "major",
        "recommendation" => "fix",
        "places" => [%{"screen" => "Engineer tab, Diff toolbar", "steps" => ["Click Send"]}],
        "evidence" => [%{"name" => "count", "kind" => "note", "text" => "2 deliveries"}]
      }
    }
  end

  test "a new finding is raised in the round running against HEAD's commit, and broadcast", %{
    task: %{id: task_id, checkout_path: worktree} = task,
    head: head,
    attrs: attrs
  } do
    expect(Git, :branch_fingerprint, fn %{checkout_path: ^worktree} -> %{head_sha: head, dirty_digest: "clean"} end)

    assert {:ok,
            %Finding{
              key: "send-twice",
              kind: :screen,
              round: 1,
              raised_in: ^head,
              status: :open,
              steps: ["Comment on 2 lines", "Click Send", "Click it again"],
              evidence: [%FindingEvidence{text: "2 deliveries", commit: ^head}],
              notes: [%FindingNote{kind: :raised, round: 1, commit: ^head}]
            }} = Pipeline.save_finding(task, attrs)

    assert_received {:output_saved, ^task_id}
  end

  test "past Review a new finding is refused and nothing is saved", %{task: task, attrs: attrs} do
    for stage <- [:finalize, :merged] do
      {:ok, moved} = Pipeline.update_task(task, %{stage: stage})
      assert {:error, {:review_finished, ^stage}} = Pipeline.save_finding(moved, attrs)
    end

    assert [] = Pipeline.list_findings(task)
  end

  test "a finding saved on a commit after round 1 was closed is raised in round 2", %{task: task, attrs: attrs} do
    {:ok, %{round: 1}} = Pipeline.save_review(task)
    stub(Git, :branch_fingerprint, fn _path -> %{head_sha: String.duplicate("b", 40), dirty_digest: "clean"} end)

    assert {:ok, %Finding{round: 2, notes: [%FindingNote{round: 2}]}} = Pipeline.save_finding(task, attrs)
  end

  test "a new finding without evidence, over a limit, holding markup or with a bad evidence entry is refused naming the field, the entry and what is wrong",
       %{task: task, attrs: attrs} do
    assert {:error, changeset} = Pipeline.save_finding(task, Map.delete(attrs, "evidence"))
    assert %{evidence: ["needs at least one highlighted code range, screenshot, file or note"]} = errors_on(changeset)

    assert {:error, changeset} = Pipeline.save_finding(task, %{attrs | "title" => String.duplicate("x", 91)})
    assert %{title: ["should be at most 90 character(s)"]} = errors_on(changeset)

    assert {:error, changeset} = Pipeline.save_finding(task, %{attrs | "problem" => "</invoke> sent twice"})
    assert %{problem: ["holds tool-call markup; write it as plain text"]} = errors_on(changeset)

    for {entry, said} <- [
          {%{"name" => "passwd", "kind" => "log", "path" => "../../../../etc/passwd"},
           %{path: ["cannot climb out of the QA directory"]}},
          {%{"name" => "The handler", "kind" => "code", "file" => "lib/a.ex"},
           %{file: ["code evidence needs the `file` and `line` it highlights"]}},
          {%{"name" => "Odd", "kind" => "bogus", "text" => "x"}, %{kind: ["is invalid"]}},
          {%{"name" => "Note", "kind" => "note"}, %{path: ["evidence needs a file or some text"]}}
        ] do
      assert {:error, changeset} = Pipeline.save_finding(task, %{attrs | "evidence" => [entry]})
      assert %{evidence: [^said]} = errors_on(changeset)
    end

    assert Pipeline.list_findings(task) == []
  end

  test "a cited screenshot the pass wrote in its pod is copied into the finding's folder in the bucket", %{
    task: task,
    head: head,
    attrs: attrs,
    bucket: bucket,
    qa: qa
  } do
    source = Path.join(qa, "shots/send-twice-1.jpg")
    File.mkdir_p!(Path.dirname(source))
    File.write!(source, "jpeg bytes")

    cited = %{
      "name" => "Send twice",
      "kind" => "screenshot",
      "path" => "shots/send-twice-1.jpg",
      "browser" => "explorer-1",
      "commit" => "made up",
      "taken_at" => "2001-01-01T00:00:00Z"
    }

    assert {:ok,
            %Finding{
              evidence: [
                %FindingEvidence{
                  path: "evidence/send-twice/" <> copied,
                  commit: ^head,
                  browser: "explorer-1",
                  taken_at: %DateTime{year: year},
                  text: nil
                }
              ]
            }} = Pipeline.save_finding(task, %{attrs | "evidence" => [cited]})

    assert year > 2001
    assert String.ends_with?(copied, "-send-twice-1.jpg")

    assert bucket_objects(bucket) == %{
             "tasks/#{task.id}/evidence/send-twice/#{copied}" => {"image/jpeg", "jpeg bytes"}
           }
  end

  test "a picture Rail took that is not in the pod is copied from the bucket", %{
    task: task,
    attrs: attrs,
    bucket: bucket
  } do
    put_bucket_object(bucket, "tasks/#{task.id}/qa/shots/bill.jpg", "image/jpeg", "taken by Rail")

    assert {:ok, %Finding{evidence: [%FindingEvidence{path: "evidence/send-twice/" <> copied}]}} =
             Pipeline.save_finding(task, %{
               attrs
               | "evidence" => [%{"name" => "The bill", "kind" => "screenshot", "path" => "shots/bill.jpg"}]
             })

    assert bucket_objects(bucket)["tasks/#{task.id}/evidence/send-twice/#{copied}"] == {"image/jpeg", "taken by Rail"}
  end

  test "a text log's opening is read into the finding, a long one is cut short, and text given is kept", %{
    task: task,
    attrs: attrs,
    qa: qa
  } do
    File.mkdir_p!(qa)
    File.write!(Path.join(qa, "server.log"), "[error] boom\n")
    File.write!(Path.join(qa, "long.log"), String.duplicate("a", 20_000))
    File.write!(Path.join(qa, "wide.log"), String.duplicate("a", 16_383) <> "é and more")
    marker = "\n[cut short here; open the file for the rest]"
    cut = String.duplicate("a", 16_384) <> marker
    wide = String.duplicate("a", 16_383) <> marker

    assert {:ok,
            %Finding{
              evidence: [
                %FindingEvidence{path: "evidence/send-twice/" <> _server, text: "[error] boom\n"},
                %FindingEvidence{path: "evidence/send-twice/" <> _long, text: ^cut},
                %FindingEvidence{path: "evidence/send-twice/" <> _wide, text: ^wide},
                %FindingEvidence{path: "evidence/send-twice/" <> _quoted, text: "[error] boom"}
              ]
            }} =
             Pipeline.save_finding(task, %{
               attrs
               | "evidence" => [
                   %{"name" => "The crash", "kind" => "log", "path" => "server.log"},
                   %{"name" => "The whole run", "kind" => "log", "path" => "long.log"},
                   %{"name" => "The accented run", "kind" => "log", "path" => "wide.log"},
                   %{"name" => "The line", "kind" => "log", "path" => "server.log", "text" => "[error] boom"}
                 ]
             })
  end

  test "a binary, non-UTF-8, empty, half-text or tool-call-holding file is attached without text", %{
    task: task,
    attrs: attrs,
    qa: qa
  } do
    File.mkdir_p!(qa)
    File.write!(Path.join(qa, "dump.bin"), <<0xFF, 0xFE, 0x00, 0x81, "x">>)
    File.write!(Path.join(qa, "latin.log"), <<"caf", 0xE9, " au lait">>)
    File.write!(Path.join(qa, "quiet.log"), "")
    File.write!(Path.join(qa, "turns.log"), String.duplicate("a", 9_000) <> <<0xFF>>)
    File.write!(Path.join(qa, "agent.log"), "[tool] save_finding\n</invoke>\n")

    evidence =
      for file <- ["dump.bin", "latin.log", "quiet.log", "turns.log", "agent.log"],
          do: %{"name" => file, "kind" => "log", "path" => file}

    assert {:ok,
            %Finding{
              evidence: [
                %FindingEvidence{path: "evidence/send-twice/" <> _dump, text: nil},
                %FindingEvidence{path: "evidence/send-twice/" <> _latin, text: nil},
                %FindingEvidence{path: "evidence/send-twice/" <> _quiet, text: nil},
                %FindingEvidence{path: "evidence/send-twice/" <> _turns, text: nil},
                %FindingEvidence{path: "evidence/send-twice/" <> _agent, text: nil}
              ]
            }} = Pipeline.save_finding(task, %{attrs | "evidence" => evidence})
  end

  test "a file already attached to the finding is cited again from the bucket without another copy", %{
    task: task,
    attrs: attrs,
    bucket: bucket,
    qa: qa
  } do
    File.mkdir_p!(Path.join(qa, "shots"))
    File.write!(Path.join(qa, "shots/bill.jpg"), "jpeg bytes")
    shot = %{"name" => "The bill", "kind" => "screenshot", "path" => "shots/bill.jpg"}

    assert {:ok, %Finding{evidence: [%FindingEvidence{path: attached}]}} =
             Pipeline.save_finding(task, %{attrs | "evidence" => [shot]})

    File.rm!(Path.join(qa, "shots/bill.jpg"))

    assert {:ok, %Finding{evidence: [%FindingEvidence{path: ^attached}, %FindingEvidence{path: ^attached}]}} =
             Pipeline.save_finding(task, %{
               "key" => "send-twice",
               "status" => "not_fixed",
               "evidence" => [%{shot | "path" => attached}]
             })

    assert [_one] = Map.keys(bucket_objects(bucket))
  end

  test "evidence naming a file that is not there is refused, naming it, and nothing is copied", %{
    task: task,
    attrs: attrs,
    bucket: bucket,
    qa: qa
  } do
    File.mkdir_p!(Path.join(qa, "shots"))
    File.write!(Path.join(qa, "shots/bill.jpg"), "jpeg bytes")

    cited = [
      %{"name" => "The bill", "kind" => "screenshot", "path" => "shots/bill.jpg"},
      %{"name" => "the log", "kind" => "log", "path" => "server.log"}
    ]

    assert {:error, changeset} = Pipeline.save_finding(task, %{attrs | "evidence" => cited})
    assert %{evidence: ["server.log is not a file in " <> _qa_dir]} = errors_on(changeset)
    assert bucket_objects(bucket) == %{}
    assert Pipeline.list_findings(task) == []
  end

  test "a directory is not a file to attach", %{task: task, attrs: attrs, bucket: bucket, qa: qa} do
    File.mkdir_p!(Path.join(qa, "shots"))

    assert {:error, changeset} =
             Pipeline.save_finding(task, %{attrs | "evidence" => [%{"name" => "x", "kind" => "log", "path" => "shots"}]})

    assert %{evidence: [refused]} = errors_on(changeset)
    assert refused =~ "shots is not a file in "
    assert bucket_objects(bucket) == %{}
  end

  test "an invalid finding citing a real file copies nothing", %{task: task, attrs: attrs, bucket: bucket, qa: qa} do
    File.mkdir_p!(Path.join(qa, "shots"))
    File.write!(Path.join(qa, "shots/bill.jpg"), "jpeg bytes")

    assert {:error, changeset} =
             Pipeline.save_finding(task, %{
               attrs
               | "title" => String.duplicate("x", 91),
                 "evidence" => [%{"name" => "The bill", "kind" => "screenshot", "path" => "shots/bill.jpg"}]
             })

    assert %{title: ["should be at most 90 character(s)"]} = errors_on(changeset)
    assert bucket_objects(bucket) == %{}
  end

  test "a later note citing a missing or climbing path is refused, and the finding is unchanged", %{
    task: task,
    attrs: attrs
  } do
    {:ok, %Finding{id: id}} = Pipeline.save_finding(task, attrs)

    assert {:error, changeset} =
             Pipeline.save_finding(task, %{
               "key" => "send-twice",
               "status" => "not_fixed",
               "evidence" => [%{"name" => "x", "kind" => "log", "path" => "gone.log"}]
             })

    assert %{evidence: ["gone.log is not a file in " <> _qa_dir]} = errors_on(changeset)

    assert {:error, %Ecto.Changeset{valid?: false}} =
             Pipeline.save_finding(task, %{
               "key" => "send-twice",
               "status" => "not_fixed",
               "evidence" => [%{"name" => "x", "kind" => "log", "path" => "../outside.log"}]
             })

    assert [%Finding{id: ^id, status: :open, evidence: [%FindingEvidence{text: "2 deliveries"}]}] =
             Pipeline.list_findings(task)
  end

  test "saving a known key again at the HEAD round 1 read notes round 1", %{task: task, head: head, attrs: attrs} do
    {:ok, %Finding{id: id}} = Pipeline.save_finding(task, %{attrs | "recommendation" => "skip"})
    {:ok, %{round: 1}} = Pipeline.save_review(task)

    assert {:ok,
            %Finding{
              id: ^id,
              notes: [%FindingNote{kind: :raised, round: 1}, %FindingNote{kind: :pass, round: 1, commit: ^head}]
            }} = Pipeline.save_finding(task, %{"key" => "send-twice", "status" => "fixed", "note" => "Sent once now."})
  end

  test "saving a known key again notes the round and commit, and leaves what it said as raised", %{
    task: task,
    attrs: attrs
  } do
    {:ok, %Finding{id: id}} = Pipeline.save_finding(task, %{attrs | "recommendation" => "skip"})
    {:ok, %{round: 1}} = Pipeline.save_review(task)
    head = String.duplicate("b", 40)
    stub(Git, :branch_fingerprint, fn _path -> %{head_sha: head, dirty_digest: "clean"} end)

    assert {:ok,
            %Finding{
              id: ^id,
              problem: "A second click sends the same comments twice.",
              fix: "Disable Send from the click until the server answers.",
              screen: "Engineer tab, Diff toolbar",
              status: :fixed,
              fixed_in: ^head,
              notes: [
                %FindingNote{kind: :raised, round: 1},
                %FindingNote{kind: :pass, round: 2, commit: ^head, status: :fixed, text: "Sent once now."}
              ]
            }} =
             Pipeline.save_finding(task, %{
               "key" => "send-twice",
               "status" => "fixed",
               "note" => "Sent once now.",
               "problem" => "Something else entirely.",
               "fix" => "Rewrite it all."
             })
  end

  test "a finding stays fixed in the commit it was first saved fixed on, and names none once failing again", %{
    task: task,
    head: head,
    attrs: attrs
  } do
    {:ok, _raised} = Pipeline.save_finding(task, %{attrs | "recommendation" => "skip"})
    fixed = %{"key" => "send-twice", "status" => "fixed"}
    {:ok, %Finding{fixed_in: ^head}} = Pipeline.save_finding(task, fixed)
    stub(Git, :branch_fingerprint, fn _path -> %{head_sha: String.duplicate("b", 40), dirty_digest: "clean"} end)

    assert {:ok, %Finding{status: :fixed, fixed_in: ^head}} = Pipeline.save_finding(task, fixed)

    assert {:ok, %Finding{status: :not_fixed, fixed_in: nil}} =
             Pipeline.save_finding(task, %{fixed | "status" => "not_fixed"})
  end

  test "a finding fixed before Rail noted its commit names none when saved fixed again, and a later fix names its HEAD",
       %{task: task, attrs: attrs} do
    {:ok, raised} = Pipeline.save_finding(task, %{attrs | "recommendation" => "skip"})
    Repo.update!(change(raised, status: :fixed))
    later = String.duplicate("b", 40)
    stub(Git, :branch_fingerprint, fn _path -> %{head_sha: later, dirty_digest: "clean"} end)
    fixed = %{"key" => "send-twice", "status" => "fixed"}

    assert {:ok, %Finding{status: :fixed, fixed_in: nil}} = Pipeline.save_finding(task, fixed)

    {:ok, %Finding{fixed_in: nil}} = Pipeline.save_finding(task, %{fixed | "status" => "not_fixed"})

    assert {:ok, %Finding{status: :fixed, fixed_in: ^later}} = Pipeline.save_finding(task, fixed)
  end

  test "a Fix finding a later round finds still failing is carried into that round, once", %{
    task: task,
    attrs: attrs
  } do
    {:ok, raised} = Pipeline.save_finding(task, attrs)
    {:ok, %{round: 1}} = Pipeline.save_review(task)
    {:ok, _ruled} = Pipeline.decide_finding(system_scope(), raised, :fix)
    stub(Git, :branch_fingerprint, fn _path -> %{head_sha: String.duplicate("b", 40), dirty_digest: "clean"} end)
    still_failing = %{"key" => "send-twice", "status" => "not_fixed", "note" => "Still sends twice."}

    assert {:ok,
            %Finding{
              carried_round: 2,
              decision: :fix,
              status: :not_fixed,
              notes: [
                %FindingNote{kind: :raised},
                %FindingNote{kind: :ruling},
                %FindingNote{kind: :pass, round: 2, status: :not_fixed},
                %FindingNote{kind: :carried, round: 2}
              ]
            } = carried} = Pipeline.save_finding(task, still_failing)

    assert Finding.outstanding?(carried)
    refute Finding.undecided?(carried)

    assert {:ok, %Finding{notes: notes}} = Pipeline.save_finding(task, still_failing)
    assert [:raised, :ruling, :pass, :carried, :pass] = Enum.map(notes, & &1.kind)
  end

  test "a Fix finding reopened after it was fixed loses its ruling and waits on a new one", %{task: task, attrs: attrs} do
    {:ok, raised} = Pipeline.save_finding(task, attrs)
    {:ok, ruled} = Pipeline.decide_finding(system_scope(), raised, :fix)
    Repo.update!(change(ruled, status: :fixed))
    reopened = %{"key" => "send-twice", "status" => "open", "note" => "A later decision brings it back."}

    assert {:ok, %Finding{decision: nil, decided_by_id: nil, status: :open, carried_round: nil} = finding} =
             Pipeline.save_finding(task, reopened)

    assert Finding.undecided?(finding)
  end

  describe "a Fix finding saved fixed" do
    setup %{task: task, attrs: attrs} do
      places = [%{"file" => "lib/send.ex", "line" => 3}, %{"file" => "lib/resend.ex", "line" => 9}]
      {:ok, raised} = Pipeline.save_finding(task, %{attrs | "places" => places})
      {:ok, ruled} = Pipeline.decide_finding(system_scope(), raised, :fix)

      %{
        ruled: ruled,
        report: %{
          "key" => "send-twice",
          "status" => "fixed",
          "covered" => [1],
          "left" => [%{"place" => 2, "reason" => " Generated from send.ex. "}],
          "test" => %{"file" => "test/send_test.exs", "name" => "sends once"},
          "files" => ["lib/send.ex", "lib/send.ex", " "],
          "note" => "Disabled on click."
        }
      }
    end

    test "is the fix round's report, fixed in HEAD's commit", %{task: task, head: head, report: report} do
      assert {:ok,
              %Finding{
                status: :fixed,
                fixed_in: ^head,
                places: [%{left_reason: nil}, %{left_reason: "Generated from send.ex."}],
                notes: [
                  %FindingNote{kind: :raised},
                  %FindingNote{kind: :ruling},
                  %FindingNote{
                    kind: :fix,
                    round: 1,
                    commit: ^head,
                    covered: ["lib/send.ex:3"],
                    left: ["lib/resend.ex:9: Generated from send.ex."],
                    files: ["lib/send.ex"],
                    test: "test/send_test.exs: sends once",
                    text: "Disabled on click."
                  }
                ]
              } = fixed} = Pipeline.save_finding(task, report)

      refute Finding.outstanding?(fixed)
    end

    test "a later fix that covers a place an earlier one left clears its reason", %{task: task, report: report} do
      {:ok, _fixed} = Pipeline.save_finding(task, report)
      {:ok, _failing} = Pipeline.save_finding(task, %{"key" => "send-twice", "status" => "not_fixed"})

      assert {:ok, %Finding{status: :fixed, places: [%{left_reason: "Only on staging."}, %{left_reason: nil}]}} =
               Pipeline.save_finding(task, %{
                 report
                 | "covered" => [2],
                   "left" => [%{"place" => 1, "reason" => "Only on staging."}]
               })
    end

    test "that covers no place, names no test, or leaves a place without a reason or unaccounted for is refused, and saves nothing",
         %{task: task, report: report} do
      assert {:error, changeset} = Pipeline.save_finding(task, Map.delete(report, "covered"))
      assert %{covered: ["is the numbers of the places, from 1, the fix covers"]} = errors_on(changeset)

      for test <- [nil, %{"file" => "test/send_test.exs"}, %{"file" => " ", "name" => "sends once"}] do
        assert {:error, changeset} = Pipeline.save_finding(task, %{report | "test" => test})
        assert %{test: ["is the `file` and `name` of the test that failed before the fix"]} = errors_on(changeset)
      end

      assert {:error, changeset} = Pipeline.save_finding(task, %{report | "left" => [%{"place" => 2, "reason" => " "}]})
      assert %{left: ["needs the reason the fix leaves each place it lists"]} = errors_on(changeset)

      assert {:error, changeset} = Pipeline.save_finding(task, Map.delete(report, "left"))

      assert %{
               covered: [
                 "leaves place 2 unaccounted for: cover it, or list it in `left` with the reason the fix leaves it"
               ]
             } =
               errors_on(changeset)

      assert [%Finding{status: :open}] = Pipeline.list_findings(task)
    end

    test "with no places needs only its test", %{task: task, ruled: ruled, report: report} do
      ruled |> Ecto.Changeset.change() |> Ecto.Changeset.put_embed(:places, []) |> Repo.update!()

      assert {:ok, %Finding{status: :fixed, notes: notes}} =
               Pipeline.save_finding(task, Map.drop(report, ["covered", "left", "files"]))

      assert %FindingNote{kind: :fix, covered: [], left: [], files: []} = List.last(notes)
    end
  end

  test "a finding ruled Don't fix is not argued again", %{task: task, attrs: attrs} do
    {:ok, raised} = Pipeline.save_finding(task, attrs)
    {:ok, _dismissed} = Pipeline.decide_finding(system_scope(), raised, :skip)

    assert {:error, changeset} = Pipeline.save_finding(task, %{"key" => "send-twice", "status" => "not_fixed"})
    assert %{key: ["was ruled Don't fix by the human, so leave it be"]} = errors_on(changeset)
  end

  test "a finding ruled New issue is left for its own issue, never fixed in this task", %{task: task, attrs: attrs} do
    {:ok, raised} = Pipeline.save_finding(task, attrs)
    {:ok, _filed_later} = Pipeline.decide_finding(system_scope(), raised, :new_issue)

    assert {:error, changeset} = Pipeline.save_finding(task, %{"key" => "send-twice", "status" => "fixed"})

    assert %{key: ["was ruled New issue by the human, a follow-up outside this task, so leave it be"]} =
             errors_on(changeset)
  end

  test "a checklist rule's id links the finding, and a calibration rule's suppresses it", %{
    task: task,
    project: project,
    attrs: attrs
  } do
    %{id: checklist_id} = learning(project, %{rule: "Send once", kind: :convention})
    %{id: calibration_id} = learning(project, %{rule: "Don't flag a missing @doc", kind: :calibration})

    assert {:ok, %Finding{rule_id: ^checklist_id, suppressed_by_id: nil}} =
             Pipeline.save_finding(task, Map.put(attrs, "checklist_rule", checklist_id))

    assert {:ok, %Finding{rule_id: nil, suppressed_by_id: ^calibration_id}} =
             Pipeline.save_finding(task, Map.put(%{attrs | "key" => "missing-doc"}, "checklist_rule", calibration_id))

    assert {:ok, %Finding{rule_id: nil, suppressed_by_id: nil}} =
             Pipeline.save_finding(task, Map.put(%{attrs | "key" => "made-up-rule"}, "checklist_rule", "lrn_none"))
  end

  test "a task with no checkout raises with no commit", %{task: task, attrs: attrs} do
    gone = %{task | checkout_path: nil}
    reject(Git, :branch_fingerprint, 1)

    assert {:ok, %Finding{raised_in: nil}} =
             Pipeline.save_finding(gone, Map.new(attrs, fn {k, v} -> {String.to_existing_atom(k), v} end))
  end
end
