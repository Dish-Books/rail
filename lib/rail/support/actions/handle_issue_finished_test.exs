defmodule Rail.Support.Actions.HandleIssueFinishedTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  import Ecto.Query

  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Repo
  alias Rail.Scope
  alias Rail.Support
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Schemas.Item, as: SupportItem
  alias Rail.Support.Workers.RunSupportAgent
  alias Rail.Triage
  alias Rail.Triage.Schemas.Item, as: TriageItem
  alias Rail.Users

  @done %{id: "done", name: "Done", state: :done}
  @canceled %{id: "canceled", name: "Canceled", state: :canceled}
  @todo %{id: "todo", name: "Todo", state: :todo}

  setup do
    %{project: project} = triage_project()
    unique = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "fin_#{unique}",
        login: "fin_#{unique}",
        name: "April Chen",
        email: "fin_#{unique}@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})
    Phoenix.PubSub.subscribe(Rail.PubSub, "support")
    %{project: project, scope: Scope.for_user(user), user: user}
  end

  test "a ticket triage created from a forwarded item brings its Done conversation back to Waiting with a draft asked for",
       %{project: project, scope: scope, user: %{id: user_id}} do
    %Conversation{id: conversation_id} = conversation = support_conversation(project)

    {:ok, forwarded} =
      Triage.create_forwarded_thread(scope, conversation, [
        %SupportItem{key: "sesame", kind: :bug, title: "Sesame", verdict: :confirmed, issue_title: "Lists sesame"}
      ])

    {:ok, _sent} = Triage.send_triage_reply(scope, forwarded)
    %Issue{} = issue = Repo.one!(from i in Issue, where: i.support_conversation_id == ^conversation_id)
    {:ok, _done} = Support.mark_support_done(scope, conversation)
    assert %Conversation{status: :done, done_by_id: ^user_id} = Repo.get!(Conversation, conversation_id)
    refute_enqueued(worker: RunSupportAgent, args: %{conversation_id: conversation_id})

    {:ok, _issue} = Issues.set_issue_status(system_scope(), issue, @done)

    assert %Conversation{status: :waiting, done_at: nil, done_by_id: nil, drafting_since: %DateTime{}} =
             Repo.get!(Conversation, conversation_id)

    assert_enqueued(worker: RunSupportAgent, args: %{conversation_id: conversation_id})
    assert_received {:support_changed, ^conversation_id}
  end

  test "a ticket created before tickets kept their conversation still reopens it through its triage item", %{
    project: project,
    scope: scope
  } do
    %Conversation{id: conversation_id} = conversation = support_conversation(project)

    {:ok, forwarded} =
      Triage.create_forwarded_thread(scope, conversation, [
        %SupportItem{key: "pdf", kind: :bug, title: "PDF", verdict: :confirmed, issue_title: "Prints the method"}
      ])

    {:ok, _sent} = Triage.send_triage_reply(scope, forwarded)
    %Issue{id: issue_id} = issue = Repo.one!(from i in Issue, where: i.support_conversation_id == ^conversation_id)
    Repo.update_all(from(i in Issue, where: i.id == ^issue_id), set: [support_conversation_id: nil])
    {:ok, _done} = Support.mark_support_done(scope, conversation)

    {:ok, _issue} = Issues.set_issue_status(system_scope(), %{issue | support_conversation_id: nil}, @canceled)

    assert %Conversation{status: :waiting, drafting_since: %DateTime{}} = Repo.get!(Conversation, conversation_id)
  end

  test "a canceled ticket an item is tracked in takes a sent conversation's reply away for a new round", %{
    project: project,
    scope: scope
  } do
    %Conversation{id: conversation_id} = support_conversation(project)
    {:ok, tracked} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Exports to Excel"})

    Repo.insert!(
      SupportItem.agent_changeset(%SupportItem{conversation_id: conversation_id}, %{
        key: "excel",
        position: 1,
        kind: :feature_request,
        title: "Export to Excel",
        verdict: :not_built,
        existing_issue_id: tracked.id
      })
    )

    Repo.update_all(from(c in Conversation, where: c.id == ^conversation_id),
      set: [
        reply_text: "Passed on.",
        reply_posted_at: DateTime.utc_now(),
        reply_posted_by_id: scope.user.id,
        send_error: "Could not forward.",
        drafted_at: DateTime.utc_now()
      ]
    )

    {:ok, %Issue{canceled_at: %DateTime{}}} = Issues.set_issue_status(system_scope(), tracked, @canceled)

    assert %Conversation{
             status: :waiting,
             reply_text: nil,
             reply_posted_at: nil,
             reply_posted_by_id: nil,
             send_error: nil,
             drafting_since: %DateTime{}
           } = Repo.get!(Conversation, conversation_id)

    assert_enqueued(worker: RunSupportAgent, args: %{conversation_id: conversation_id})
  end

  test "a follow-up counts once its round was sent and it was not ignored", %{project: project, scope: scope} do
    %Conversation{id: sent_id} = sent = support_conversation(project)
    %Conversation{id: unsent_id} = unsent = support_conversation(project)
    %Conversation{id: ignored_id} = ignored = support_conversation(project)
    {:ok, existing} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Ruling jumps"})
    now = DateTime.utc_now()

    for {conversation, fields} <- [
          {sent, [sent_at: now]},
          {unsent, []},
          {ignored, [sent_at: now, ignored: true]}
        ] do
      {:ok, forwarded} =
        Triage.create_forwarded_thread(scope, conversation, [
          %SupportItem{key: "jumps", kind: :bug, title: "Jumps", verdict: :confirmed, issue_title: "Jumps"}
        ])

      Repo.update_all(from(i in TriageItem, where: i.thread_id == ^forwarded.id),
        set: [existing_issue_id: existing.id, issue_title: nil] ++ fields
      )

      {:ok, _done} = Support.mark_support_done(scope, conversation)
    end

    {:ok, _issue} = Issues.set_issue_status(system_scope(), existing, @done)

    assert %Conversation{status: :waiting} = Repo.get!(Conversation, sent_id)
    assert %Conversation{status: :done} = Repo.get!(Conversation, unsent_id)
    assert %Conversation{status: :done} = Repo.get!(Conversation, ignored_id)
    refute_enqueued(worker: RunSupportAgent, args: %{conversation_id: unsent_id})
    refute_enqueued(worker: RunSupportAgent, args: %{conversation_id: ignored_id})
  end

  test "a conversation in another project that names the ticket stays as it was", %{project: project, user: user} do
    %{project: other} = triage_project()
    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id, other.id]})
    %Conversation{id: conversation_id} = conversation = support_conversation(other)
    {:ok, tracked} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Exports to Excel"})

    Repo.insert!(
      SupportItem.agent_changeset(%SupportItem{conversation_id: conversation_id}, %{
        key: "excel",
        position: 1,
        kind: :feature_request,
        title: "Export to Excel",
        verdict: :not_built,
        existing_issue_id: tracked.id
      })
    )

    {:ok, _done} = Support.mark_support_done(Scope.for_user(user), conversation)
    {:ok, _issue} = Issues.set_issue_status(system_scope(), tracked, @done)

    assert %Conversation{status: :done, drafting_since: nil} = Repo.get!(Conversation, conversation_id)
  end

  test "Done to Canceled reopens nothing; finishing again after a reopen reopens again", %{
    project: project,
    scope: scope
  } do
    %Conversation{id: conversation_id} = conversation = support_conversation(project)
    {:ok, tracked} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Exports to Excel"})

    Repo.insert!(
      SupportItem.agent_changeset(%SupportItem{conversation_id: conversation_id}, %{
        key: "excel",
        position: 1,
        kind: :feature_request,
        title: "Export to Excel",
        verdict: :not_built,
        existing_issue_id: tracked.id
      })
    )

    {:ok, done} = Issues.set_issue_status(system_scope(), tracked, @done)
    assert %Conversation{status: :waiting} = Repo.get!(Conversation, conversation_id)

    {:ok, _done} = Support.mark_support_done(scope, conversation)
    {:ok, canceled} = Issues.set_issue_status(system_scope(), done, @canceled)
    assert %Conversation{status: :done} = Repo.get!(Conversation, conversation_id)

    {:ok, todo} = Issues.set_issue_status(system_scope(), canceled, @todo)
    assert %Conversation{status: :done} = Repo.get!(Conversation, conversation_id)

    {:ok, _done} = Issues.set_issue_status(system_scope(), todo, @done)
    assert %Conversation{status: :waiting} = Repo.get!(Conversation, conversation_id)
  end
end
