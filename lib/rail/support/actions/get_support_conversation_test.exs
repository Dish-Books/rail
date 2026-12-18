defmodule Rail.Support.Actions.GetSupportConversationTest do
  use Rail.DataCase, async: true

  alias Rail.Intercom
  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Projects.Schemas.Project
  alias Rail.Scope
  alias Rail.Support
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Schemas.IntercomWorkspace
  alias Rail.Support.Schemas.Item
  alias Rail.Support.Schemas.Message
  alias Rail.Triage
  alias Rail.Triage.Schemas.Item, as: TriageItem
  alias Rail.Triage.Schemas.Thread
  alias Rail.Users

  setup %{project: project} do
    Req.Test.expect(Intercom, &Req.Test.json(&1, %{"app" => %{"id_code" => "app_#{System.unique_integer([:positive])}"}}))

    {:ok, workspace} =
      Support.create_intercom_workspace(system_scope(), project, %{
        "name" => "Support",
        "access_token" => "tok",
        "client_id" => "cid",
        "client_secret" => "sec"
      })

    Req.Test.expect(Intercom, fn conn ->
      Req.Test.json(conn, %{
        "id" => "c1",
        "created_at" => 1_790_000_000,
        "updated_at" => 1_790_000_100,
        "source" => %{"id" => "s1", "author" => %{"type" => "user", "name" => "Marta"}, "body" => "First"},
        "conversation_parts" => %{
          "conversation_parts" => [
            %{
              "id" => "p1",
              "part_type" => "comment",
              "created_at" => 1_790_000_060,
              "author" => %{"type" => "admin"},
              "body" => "A minute later"
            }
          ]
        }
      })
    end)

    {:ok, %Conversation{id: conversation_id}} = Support.sync_intercom_conversation(workspace, "c1")
    %{conversation_id: conversation_id, workspace_id: workspace.id}
  end

  test "loads the conversation with everything its page shows, messages oldest first", %{
    conversation_id: conversation_id,
    workspace_id: workspace_id,
    project: %{id: project_id}
  } do
    assert {:ok,
            %Conversation{
              id: ^conversation_id,
              project: %Project{id: ^project_id},
              intercom_workspace: %IntercomWorkspace{id: ^workspace_id},
              reply_posted_by: nil,
              done_by: nil,
              messages: [%Message{external_id: "s1"}, %Message{external_id: "p1"}],
              items: [],
              chat_messages: []
            }} = Support.get_support_conversation(user_scope(project_ids: [project_id]), conversation_id)
  end

  test "a conversation in a project the scope cannot see, or one that is gone, is not found", %{
    conversation_id: conversation_id
  } do
    assert {:error, :not_found} = Support.get_support_conversation(user_scope(project_ids: []), conversation_id)
    assert {:error, :not_found} = Support.get_support_conversation(system_scope(), "scv_gone")
  end

  test "its tickets load with it: created from it, tracked by its items and followed up from its forwarded threads", %{
    conversation_id: conversation_id,
    project: project
  } do
    unique = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{github_id: "gsc_#{unique}", login: "gsc_#{unique}", email: "gsc_#{unique}@x.com"})

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})
    scope = Scope.for_user(user)
    {:ok, conversation} = Support.get_support_conversation(scope, conversation_id)

    {:ok, %Issue{id: tracked_id}} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Tracked"})
    {:ok, %Issue{id: followed_id}} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Followed"})
    {:ok, %Issue{id: ignored_id}} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Ignored"})
    {:ok, %Issue{id: unsent_id}} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Unsent"})
    other = support_conversation(project)

    {:ok, _elsewhere} =
      Issues.create_issue(system_scope(), project, %{origin: :triage, title: "Other's", support_conversation_id: other.id})

    Repo.insert!(
      Item.agent_changeset(%Item{conversation_id: conversation_id}, %{
        key: "tracked",
        position: 1,
        kind: :bug,
        title: "Tracked",
        verdict: :confirmed,
        existing_issue_id: tracked_id
      })
    )

    forward = fn key, title ->
      {:ok, thread} =
        Triage.create_forwarded_thread(scope, conversation, [
          %Item{key: key, kind: :bug, title: title, verdict: :confirmed, issue_title: title}
        ])

      thread
    end

    %Thread{id: sent_id} = sent = forward.("sesame", "Lists sesame")

    followed = forward.("jumps", "Jumps")
    ignored = forward.("ignored", "Ignored")
    unsent = forward.("unsent", "Unsent")

    Repo.update_all(from(i in TriageItem, where: i.thread_id == ^followed.id),
      set: [existing_issue_id: followed_id, issue_title: nil, sent_at: DateTime.utc_now()]
    )

    Repo.update_all(from(i in TriageItem, where: i.thread_id == ^ignored.id),
      set: [existing_issue_id: ignored_id, issue_title: nil, sent_at: DateTime.utc_now(), ignored: true]
    )

    Repo.update_all(from(i in TriageItem, where: i.thread_id == ^unsent.id),
      set: [existing_issue_id: unsent_id, issue_title: nil]
    )

    {:ok, _sent} = Triage.send_triage_reply(scope, sent)

    assert {:ok,
            %Conversation{
              created_issues: [%Issue{title: "Lists sesame", id: created_id}],
              items: [%Item{existing_issue: %Issue{id: ^tracked_id}}],
              forwarded_threads: threads
            } = loaded} = Support.get_support_conversation(scope, conversation_id)

    assert [%Thread{items: [%TriageItem{created_issue: %Issue{id: ^created_id}}]}] =
             Enum.filter(threads, &(&1.id == sent_id))

    assert [%Issue{id: ^tracked_id}, %Issue{id: ^followed_id}, %Issue{id: ^created_id}] =
             Conversation.calculate_issues(loaded)
  end
end
