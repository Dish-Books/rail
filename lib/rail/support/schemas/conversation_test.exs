defmodule Rail.Support.Schemas.ConversationTest do
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Support.Schemas.ChatMessage
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Schemas.Item
  alias Rail.Support.Schemas.Message
  alias Rail.Triage.Schemas.Item, as: TriageItem
  alias Rail.Triage.Schemas.Thread

  test "the import starts a closed conversation Done and anything else Waiting" do
    assert :done = Conversation.calculate_first_status("closed")
    assert :waiting = Conversation.calculate_first_status("open")
    assert :waiting = Conversation.calculate_first_status("snoozed")
    assert [:waiting, :done] = Conversation.statuses()
  end

  test "only a customer message newer than Mark done reopens a Done conversation" do
    done = %Conversation{status: :done, done_at: ~U[2026-11-20 10:00:00Z]}

    assert Conversation.reopened?(done, ~U[2026-11-20 10:05:00Z])
    refute Conversation.reopened?(done, ~U[2026-11-20 09:55:00Z])
    refute Conversation.reopened?(done, nil)
    refute Conversation.reopened?(%Conversation{status: :waiting}, ~U[2026-11-20 10:05:00Z])
  end

  test "Mark done records who and when" do
    assert %Ecto.Changeset{changes: %{status: :done, done_by_id: "usr_1", done_at: %DateTime{}}} =
             Conversation.done_changeset(%Conversation{}, "usr_1")
  end

  test "the draft changeset takes only the reply" do
    assert %Ecto.Changeset{changes: %{reply_text: "Hi"} = changes} =
             Conversation.draft_changeset(%Conversation{}, %{"reply_text" => "Hi", "status" => "done"})

    refute Map.has_key?(changes, :status)
  end

  test "a reply's \\r\\n line breaks are stored as \\n, so the stored text sent back is no change" do
    conversation = %Conversation{reply_text: "Hi\n\nPassed on."}

    assert Conversation.draft_changeset(conversation, %{"reply_text" => "Hi\r\n\r\nPassed on."}).changes == %{}

    assert %Ecto.Changeset{changes: %{reply_text: nil}} =
             Conversation.draft_changeset(conversation, %{"reply_text" => ""})
  end

  test "Send's label counts the items it forwards, and only forwards once the reply is posted" do
    to_forward = %Item{issue_title: "Sesame shows on the sheet"}
    tracked = %Item{existing_issue_id: "iss_1", issue_title: "Tracked"}
    forwarded = %Item{issue_title: "Done", forwarded_at: ~U[2026-11-20 10:00:00Z]}
    untitled = %Item{issue_title: "  "}

    assert "Send reply & forward 1 to dev" =
             Conversation.send_label(%Conversation{items: [to_forward, tracked, forwarded, untitled]})

    assert "Send reply" = Conversation.send_label(%Conversation{items: [tracked]})

    assert "Forward 1 to dev" =
             Conversation.send_label(%Conversation{reply_posted_at: ~U[2026-11-20 10:00:00Z], items: [to_forward]})
  end

  test "drafting while a pass is asked for or running" do
    assert Conversation.drafting?(%Conversation{drafting_since: ~U[2026-11-20 10:00:00Z]})
    refute Conversation.drafting?(%Conversation{})
  end

  test "the title, else the first message, else who wrote in" do
    assert "Sesame" = Conversation.title_or_preview(%Conversation{title: "Sesame"})
    assert "Hello" = Conversation.title_or_preview(%Conversation{title: "", messages: [%Message{text: "Hello"}]})

    assert "Conversation with Marta" =
             Conversation.title_or_preview(%Conversation{customer_name: "Marta", messages: [%Message{text: ""}]})

    assert "Conversation with a customer" = Conversation.title_or_preview(%Conversation{})
  end

  test "the transcript quotes every message in order, with who wrote it, as what, when, and its files" do
    messages = [
      %Message{
        kind: :customer,
        author_name: "Marta",
        text: "Two bugs.\n\nSee **this**",
        posted_at: ~U[2026-11-20 10:00:00Z]
      },
      %Message{
        kind: :note,
        author_name: "Sam",
        text: "",
        posted_at: ~U[2026-11-20 10:05:00Z],
        attachments: [%Message.Attachment{name: "shot.png", url: "https://files.example/shot.png"}]
      },
      %Message{kind: :teammate, author_name: "Sam", text: "Passed on.", posted_at: ~U[2026-11-20 10:06:00Z]},
      %Message{kind: :bot, author_name: "Fin", text: "Anything else?", posted_at: ~U[2026-11-20 10:07:00Z]}
    ]

    assert Conversation.calculate_transcript(%Conversation{customer_name: "Marta", messages: messages}) ==
             """
             The Intercom conversation with Marta this ticket came from:

             **Marta** (customer) · Nov 20, 2026 10:00 UTC
             > Two bugs.
             >
             > See **this**

             **Sam** (internal note) · Nov 20, 2026 10:05 UTC
             > [shot.png](https://files.example/shot.png)

             **Sam** (teammate) · Nov 20, 2026 10:06 UTC
             > Passed on.

             **Fin** (bot) · Nov 20, 2026 10:07 UTC
             > Anything else?\
             """

    assert "The Intercom conversation with the customer this ticket came from:" =
             Conversation.calculate_transcript(%Conversation{messages: []})
  end

  test "a pass works in its own scratch folder" do
    conversation = %Conversation{id: "scv_1", project_id: "prj_1"}

    assert String.ends_with?(Conversation.scratch_path(conversation), "/prj_1/support/scv_1")
  end

  test "the chat box gives way to nothing with no rule waiting, and to the oldest undecided one with the count" do
    assert {nil, 0} = Conversation.next_rule(%Conversation{learning_proposals: []})
    assert {nil, 0} = Conversation.next_rule(%Conversation{learning_proposals: [%LearningProposal{status: :approved}]})

    proposals = [
      %LearningProposal{id: "lpr_decided", status: :rejected},
      %LearningProposal{id: "lpr_oldest", status: :pending},
      %LearningProposal{id: "lpr_newer", status: :pending}
    ]

    assert {%LearningProposal{id: "lpr_oldest"}, 2} = Conversation.next_rule(%Conversation{learning_proposals: proposals})
  end

  test "a proposing line's note ends with who decided each rule, falling back to their login" do
    conversation = %Conversation{
      chat_messages: [
        %ChatMessage{id: "sct_1", author: :agent, changes: "Edited the reply · Proposed 2 rules"},
        %ChatMessage{id: "sct_2", author: :agent, changes: nil},
        %ChatMessage{id: "sct_3", author: :agent, changes: "Proposed a rule"},
        %ChatMessage{id: "sct_4", author: :agent, changes: "Proposed a rule"}
      ],
      learning_proposals: [
        %LearningProposal{support_chat_message_id: "sct_1", status: :approved, decided_by: %{name: "Dana Kim"}},
        %LearningProposal{support_chat_message_id: "sct_1", status: :rejected, decided_by: %{name: "", login: "dkim"}},
        %LearningProposal{support_chat_message_id: "sct_2", status: :approved, decided_by: nil},
        %LearningProposal{support_chat_message_id: "sct_3", status: :pending}
      ]
    }

    assert [
             %ChatMessage{changes: "Edited the reply · Proposed 2 rules · Approved by Dana Kim · Rejected by dkim"},
             %ChatMessage{changes: "Approved by someone"},
             %ChatMessage{changes: "Proposed a rule"},
             %ChatMessage{changes: "Proposed a rule"}
           ] = Conversation.calculate_chat_lines(conversation)
  end

  test "its tickets come from every link, once each, oldest first, and only in its own project" do
    created = %Issue{id: "iss_b", project_id: "prj_1", identifier: "RAIL-41", inserted_at: ~U[2026-12-02 10:00:00Z]}
    tracked = %Issue{id: "iss_c", project_id: "prj_1", identifier: "RAIL-12", inserted_at: ~U[2026-12-01 10:00:00Z]}
    same_time = %Issue{id: "iss_a", project_id: "prj_1", identifier: "RAIL-40", inserted_at: ~U[2026-12-02 10:00:00Z]}
    followed = %Issue{id: "iss_d", project_id: "prj_1", identifier: "RAIL-9", inserted_at: ~U[2026-12-03 10:00:00Z]}
    unsent = %Issue{id: "iss_e", project_id: "prj_1", identifier: "RAIL-8", inserted_at: ~U[2026-12-03 10:00:00Z]}
    ignored = %Issue{id: "iss_f", project_id: "prj_1", identifier: "RAIL-7", inserted_at: ~U[2026-12-03 10:00:00Z]}
    elsewhere = %Issue{id: "iss_g", project_id: "prj_2", identifier: "OPS-1", inserted_at: ~U[2026-12-03 10:00:00Z]}
    sent_at = ~U[2026-12-03 11:00:00Z]

    conversation = %Conversation{
      project_id: "prj_1",
      created_issues: [created],
      items: [%Item{existing_issue: tracked}, %Item{existing_issue: nil}, %Item{existing_issue: elsewhere}],
      forwarded_threads: [
        %Thread{
          items: [
            %TriageItem{created_issue: created},
            %TriageItem{created_issue: same_time},
            %TriageItem{existing_issue: followed, sent_at: sent_at},
            %TriageItem{existing_issue: unsent},
            %TriageItem{existing_issue: ignored, sent_at: sent_at, ignored: true},
            %TriageItem{existing_issue: tracked, sent_at: sent_at}
          ]
        }
      ]
    }

    assert [%Issue{id: "iss_c"}, %Issue{id: "iss_a"}, %Issue{id: "iss_b"}, %Issue{id: "iss_d"}] =
             Conversation.calculate_issues(conversation)

    assert [] =
             Conversation.calculate_issues(%Conversation{
               project_id: "prj_1",
               created_issues: [],
               items: [],
               forwarded_threads: []
             })
  end

  test "a ticket finished after the latest teammate message is finished since the last reply" do
    done = %Issue{
      id: "iss_1",
      project_id: "prj_1",
      state: :done,
      completed_at: ~U[2026-12-05 10:00:00Z],
      inserted_at: ~U[2026-12-01 10:00:00Z]
    }

    canceled = %Issue{
      id: "iss_2",
      project_id: "prj_1",
      state: :canceled,
      canceled_at: ~U[2026-12-05 11:00:00Z],
      inserted_at: ~U[2026-12-01 11:00:00Z]
    }

    open = %Issue{id: "iss_3", project_id: "prj_1", state: :in_review, inserted_at: ~U[2026-12-01 12:00:00Z]}

    canceled_before_the_change = %Issue{
      id: "iss_4",
      project_id: "prj_1",
      state: :canceled,
      inserted_at: ~U[2026-12-01 13:00:00Z]
    }

    conversation = %Conversation{
      project_id: "prj_1",
      created_issues: [done, canceled, open, canceled_before_the_change],
      items: [],
      forwarded_threads: [],
      messages: [
        %Message{kind: :customer, posted_at: ~U[2026-12-01 09:00:00Z]},
        %Message{kind: :teammate, posted_at: ~U[2026-12-04 09:00:00Z]},
        %Message{kind: :customer, posted_at: ~U[2026-12-06 09:00:00Z]}
      ]
    }

    assert [%Issue{id: "iss_1"}, %Issue{id: "iss_2"}] = Conversation.calculate_finished_issues(conversation)
    assert [%Issue{id: "iss_3"}] = Conversation.calculate_open_issues(conversation)

    replied_since = %{
      conversation
      | messages: [%Message{kind: :teammate, posted_at: ~U[2026-12-05 10:30:00Z]} | conversation.messages]
    }

    assert [%Issue{id: "iss_2"}] = Conversation.calculate_finished_issues(replied_since)

    replied_after_both = %{
      conversation
      | messages: [%Message{kind: :teammate, posted_at: ~U[2026-12-05 12:00:00Z]} | conversation.messages]
    }

    assert [] = Conversation.calculate_finished_issues(replied_after_both)
  end

  test "with no teammate message, a ticket counts as finished since the first message" do
    done = %Issue{
      id: "iss_1",
      project_id: "prj_1",
      state: :done,
      completed_at: ~U[2026-12-05 10:00:00Z],
      inserted_at: ~U[2026-12-01 10:00:00Z]
    }

    conversation = %Conversation{
      project_id: "prj_1",
      created_issues: [done],
      items: [],
      forwarded_threads: [],
      messages: [
        %Message{kind: :customer, posted_at: ~U[2026-12-06 09:00:00Z]},
        %Message{kind: :bot, posted_at: ~U[2026-12-01 09:00:00Z]}
      ]
    }

    assert [%Issue{id: "iss_1"}] = Conversation.calculate_finished_issues(conversation)

    assert [] =
             Conversation.calculate_finished_issues(%{
               conversation
               | messages: [%Message{kind: :customer, posted_at: ~U[2026-12-05 11:00:00Z]}]
             })

    assert [] = Conversation.calculate_finished_issues(%{conversation | messages: []})
  end

  test "a reopen moves a Done conversation to Waiting, and a posted reply starts a new round" do
    sent = %Conversation{
      status: :done,
      done_at: ~U[2026-12-05 10:00:00Z],
      done_by_id: "usr_1",
      reply_text: "Passed on.",
      reply_posted_at: ~U[2026-12-04 10:00:00Z],
      reply_posted_by_id: "usr_1",
      send_error: "Could not forward."
    }

    assert %Ecto.Changeset{
             changes: %{
               status: :waiting,
               done_at: nil,
               done_by_id: nil,
               reply_text: nil,
               reply_posted_at: nil,
               reply_posted_by_id: nil,
               send_error: nil
             }
           } = Conversation.reopen_changeset(sent)

    unchanged = %{}

    assert %Ecto.Changeset{changes: ^unchanged} =
             Conversation.reopen_changeset(%Conversation{status: :waiting, reply_text: "A draft"})
  end
end
