defmodule RailWeb.SupportLiveTest do
  use RailWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Repo
  alias Rail.Scope
  alias Rail.Support
  alias Rail.Support.Schemas.ChatMessage
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Schemas.IntercomWorkspace
  alias Rail.Support.Schemas.Message
  alias Rail.Tools
  alias Rail.Triage
  alias Rail.Triage.Schemas.Thread
  alias Rail.Users

  setup %{conn: conn} do
    %{project: project} = triage_project()
    unique = System.unique_integer([:positive])
    app_id = "app#{unique}"

    Req.Test.stub(Rail.Intercom, fn conn ->
      assert %{method: "GET", host: "downloads.intercomcdn.com"} = conn
      Plug.Conn.send_resp(conn, 200, "file-bytes")
    end)

    Req.Test.expect(Rail.Intercom, &Req.Test.json(&1, %{"app" => %{"id_code" => app_id}}))

    {:ok, workspace} =
      Support.create_intercom_workspace(system_scope(), project, %{
        "name" => "Dishbooks Support",
        "access_token" => "tok",
        "client_id" => "cid",
        "client_secret" => "sec"
      })

    parts = [
      %{
        "id" => "p1",
        "part_type" => "comment",
        "created_at" => 1_790_000_060,
        "body" => "<p>I can help with recipes!</p>",
        "author" => %{"type" => "bot", "name" => "Fin"}
      },
      %{
        "id" => "p2",
        "part_type" => "comment",
        "created_at" => 1_790_000_120,
        "body" => "<p>The allergen sheet misses sesame.</p>",
        "author" => %{"type" => "user", "name" => "Marta Kowalczyk"},
        "attachments" => [
          %{
            "name" => "allergen-sheet.png",
            "url" => "https://downloads.intercomcdn.com/sheet.png",
            "content_type" => "image/png",
            "filesize" => 98_304
          },
          %{
            "name" => "recipe.pdf",
            "url" => "https://downloads.intercomcdn.com/recipe.pdf",
            "content_type" => "application/pdf",
            "filesize" => 188_416
          }
        ]
      },
      %{
        "id" => "p3",
        "part_type" => "note",
        "created_at" => 1_790_000_180,
        "body" => "<p>Looks like a bug.</p>",
        "author" => %{"type" => "admin", "name" => "Dana Whitfield"}
      },
      %{
        "id" => "p4",
        "part_type" => "comment",
        "created_at" => 1_790_000_240,
        "body" => "<p>Checking now.</p>",
        "author" => %{"type" => "admin", "name" => "Dana Whitfield"}
      }
    ]

    payload = %{
      "id" => "c#{unique}",
      "created_at" => 1_790_000_000,
      "updated_at" => 1_790_000_240,
      "state" => "open",
      "source" => %{
        "id" => "s1",
        "body" => "<p>How do I scale a recipe to 40 covers?</p>",
        "author" => %{"type" => "user", "name" => "Marta Kowalczyk", "email" => "marta@harbourstreetkitchen.co.uk"}
      },
      "conversation_parts" => %{"conversation_parts" => parts}
    }

    Req.Test.expect(Rail.Intercom, &Req.Test.json(&1, payload))
    {:ok, conversation} = Support.sync_intercom_conversation(workspace, payload["id"], imported: true)

    Req.Test.stub(Rail.Intercom, fn
      %{method: "GET", host: "api.intercom.io", request_path: "/conversations/" <> _id} = conn ->
        Req.Test.json(conn, payload)

      conn ->
        assert %{method: "GET", host: "downloads.intercomcdn.com"} = conn
        Plug.Conn.send_resp(conn, 200, "file-bytes")
    end)

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "sup_#{unique}",
        login: "sup_#{unique}",
        name: "Dana Whitfield",
        email: "sup_#{unique}@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})

    {:ok, tracked} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "A recipe scales from an event's covers"})

    items = [
      %{
        "key" => "sesame",
        "kind" => "bug",
        "title" => "The allergen sheet lists sesame for tahini",
        "verdict" => "confirmed",
        "summary" => "Tahini sits under Seeds.",
        "issue" => %{
          "title" => "The allergen sheet lists sesame",
          "description" => "d",
          "priority" => "urgent",
          "estimate" => 2
        }
      },
      %{
        "key" => "pdf",
        "kind" => "bug",
        "title" => "A recipe's PDF prints the whole method",
        "verdict" => "not_reproduced",
        "issue" => %{"title" => "The PDF prints the whole method", "description" => "d", "priority" => "high"}
      },
      %{
        "key" => "scale",
        "kind" => "feature_request",
        "title" => "Scale from covers",
        "verdict" => "partly_built",
        "existing_issue" => tracked.identifier
      }
    ]

    result = %{
      "title" => "Scaling a recipe, and sesame",
      "message" => "**Sesame is a real bug.** Scaling is tracked in #{tracked.identifier}.",
      "reply" => "Hi Marta,\n\nWe've passed both on to the dev team.",
      "items" => items
    }

    pass = fn result ->
      expect(Tools, :run_agent, fn _role, _argv, _opts ->
        conversation |> Conversation.scratch_path() |> Path.join("result.json") |> File.write!(Jason.encode!(result))
        {:ok, ""}
      end)

      {:ok, _drafting} = Support.draft_support_reply(system_scope(), conversation)
      :ok = Support.run_support_agent(conversation)
    end

    link = fn user ->
      {:ok, user} =
        Users.update_user(system_scope(), user, %{
          intercom_admin_id: "7",
          intercom_app_id: app_id,
          intercom_name: "Dana W.",
          intercom_access_token: "ic-tok"
        })

      user
    end

    %{
      conn: log_in_user(conn, user),
      user: user,
      project: project,
      workspace: workspace,
      payload: payload,
      conversation: conversation,
      tracked: tracked,
      result: result,
      pass: pass,
      link: link
    }
  end

  test "a role without the Support tab is sent to its own first tab", %{conn: conn} do
    id = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "support_live_role_#{id}",
        login: "support_live-role-#{id}",
        email: "support_live_role_#{id}@example.com"
      })

    for {role, home} <- [tester: "/testing"] do
      {:ok, user} = Users.update_user(system_scope(), user, %{roles: [role]})

      assert {:error, {:redirect, %{to: ^home}}} = live(log_in_user(conn, user), ~p"/support")
    end
  end

  test "the queue and the conversation show every message by who sent it, with its files", %{
    conn: conn,
    conversation: %Conversation{id: id, external_id: external_id},
    workspace: workspace
  } do
    {:ok, view, _html} = live(conn, ~p"/support")

    assert has_element?(view, "#support-filter-waiting", "Waiting · 1")
    assert has_element?(view, "#support-filter-drafting", "Drafting · 0")
    assert has_element?(view, "#support-filter-done", "Done · 0")
    assert has_element?(view, "#support-workspaces", "Intercom · Dishbooks Support")
    assert has_element?(view, "#support-row-#{id}[aria-current='true']", "Marta Kowalczyk")
    assert has_element?(view, "#support-row-#{id}", "marta@harbourstreetkitchen.co.uk")
    assert has_element?(view, "#support-row-#{id}", "How do I scale a recipe to 40 covers?")

    assert has_element?(view, "#support-conversation", "5 messages")
    assert has_element?(view, ~s(#open-in-intercom[href="#{IntercomWorkspace.inbox_url(workspace, external_id)}"]))
    assert has_element?(view, "[data-qa='support-message'][data-kind='customer']", "Customer")
    assert has_element?(view, "[data-qa='support-message'][data-kind='customer']", "MK")
    assert has_element?(view, "[data-qa='support-message'][data-kind='bot']", "BOT")
    assert has_element?(view, "[data-qa='support-message'][data-kind='bot']", "Fin")
    assert has_element?(view, "[data-qa='support-message'][data-kind='note']", "Internal note")
    assert has_element?(view, "[data-qa='support-message'][data-kind='teammate']", "Teammate")
    assert has_element?(view, "#support-conversation time[phx-hook='LocalTime']")

    assert has_element?(
             view,
             ~s(#support-conversation img[src="https://downloads.intercomcdn.com/sheet.png"][alt="allergen-sheet.png"])
           )

    assert has_element?(
             view,
             ~s(#support-conversation a[href="https://downloads.intercomcdn.com/recipe.pdf"]),
             "recipe.pdf"
           )

    assert has_element?(view, ~s(#support-conversation a[href="https://downloads.intercomcdn.com/recipe.pdf"]), "184 KB")

    assert has_element?(view, "#support-no-draft", "No draft yet. The agent has not read this conversation.")
    assert has_element?(view, "#support-chat-empty")
    refute has_element?(view, "#support-tickets")
  end

  test "filters patch the queue, and an empty one says what is connected", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/support")

    view |> element("#support-filter-done") |> render_click()
    assert_patch(view, ~p"/support?filter=done")
    assert has_element?(view, "#support-queue-empty", "No conversation is done yet.")
    assert has_element?(view, "#support-queue-empty", "Dishbooks Support is connected")
    assert has_element?(view, "#support-no-conversation", "Pick a conversation from the queue.")

    {:ok, view, _html} = live(conn, ~p"/support?filter=drafting")
    assert has_element?(view, "#support-queue-empty", "The agent is not drafting anything.")

    send(view.pid, {:issue_created, "iss_new"})
    send(view.pid, {:triage_changed, "tth_new"})
    assert has_element?(view, "#support-no-conversation")
    refute :sys.get_state(view.pid).socket.assigns.reload_scheduled
  end

  test "with no workspace connected the queue says who adds one", %{conn: conn} do
    Repo.delete_all(IntercomWorkspace)

    {:ok, view, _html} = live(conn, ~p"/support")
    assert has_element?(view, "#support-queue-empty", "No conversation is waiting on you.")
    assert has_element?(view, "#support-queue-empty", "An admin adds one in Settings, Intercom.")
    refute has_element?(view, "#support-workspaces")
  end

  test "Draft a reply starts the agent: the reply is read-only, Send waits and the chat is off", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result
  } do
    pass.(result)
    Repo.update_all(Conversation, set: [drafting_since: nil])

    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    render_click(view, "draft", %{})

    assert has_element?(view, "#support-drafting", "Running")
    assert has_element?(view, "#support-chat-running", "Running")
    assert has_element?(view, "#support-reply[readonly]")
    assert has_element?(view, "#support-send-button[disabled]")
    assert has_element?(view, "#support-chat-text[disabled]")
    assert has_element?(view, "#support-send-hint", "Send waits until the agent finishes.")
    assert has_element?(view, "#support-filter-drafting", "Drafting · 1")
    refute has_element?(view, "#support-badge")

    view |> form("#support-reply-form", %{"conversation" => %{"reply_text" => "Typed"}}) |> render_change()
    assert has_element?(view, "#support-send-failed", "The agent is still working on the draft.")

    render_change(view, "chat_change", %{"_target" => ["chat_message", "text"]})
    assert has_element?(view, "#support-chat-running", "Running")
  end

  test "a no-draft conversation's Draft a reply button asks for a draft", %{conn: conn, conversation: conversation} do
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    view |> element("#draft-reply-button") |> render_click()

    assert has_element?(view, "#support-drafting")
    assert %Conversation{drafting_since: %DateTime{}} = Repo.get!(Conversation, conversation.id)
  end

  test "the draft lists what goes to dev and what is tracked, and the chat shows the agent's answer", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result,
    tracked: tracked
  } do
    pass.(result)

    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")

    assert has_element?(view, "#support-conversation-title", "Scaling a recipe, and sesame")
    assert has_element?(view, "#support-forward-list", "Forward to dev · 2")
    assert has_element?(view, "[data-qa='support-item']", "The allergen sheet lists sesame for tahini")
    assert has_element?(view, "[data-qa='support-item']", "Could not reproduce")
    assert has_element?(view, "#support-tracked", "1 not forwarded:")
    assert has_element?(view, "#support-tracked", "item 3 is tracked in")
    assert has_element?(view, "#support-tracked", "#{tracked.identifier} · #{Issue.state_label(tracked.state)}")
    assert has_element?(view, "#support-reply", "We've passed both on to the dev team.")
    assert has_element?(view, "[data-qa='support-chat-line'] strong", "Sesame is a real bug.")
    assert has_element?(view, "[data-qa='support-chat-line']", "Added item 1 · Added item 2 · Added item 3")
    refute has_element?(view, "[data-qa='support-item']", "Mark done")
  end

  test "unlinked, Send is disabled with a prompt to link, and a send says why", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result
  } do
    pass.(result)
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")

    assert has_element?(view, "#support-link-prompt", "Link your Intercom account to send this as yourself.")
    assert has_element?(view, ~s(#link-intercom[href="/settings/connected-accounts"]))
    assert has_element?(view, "#support-send-button[disabled]", "Send reply & forward 2 to dev")
    assert has_element?(view, "#support-send-hint", "Posts in Intercom as you, then forwards to triage.")

    render_click(view, "send", %{})
    assert has_element?(view, "#support-send-failed", "Link your Intercom account to send this as yourself.")
  end

  test "linking in another tab enables Send, and someone else's change is ignored", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result,
    user: user,
    link: link
  } do
    pass.(result)
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    assert has_element?(view, "#support-link-prompt")

    send(view.pid, {:users_changed, "usr_someone_else"})
    assert has_element?(view, "#support-link-prompt")

    link.(user)
    send(view.pid, {:users_changed, user.id})

    refute has_element?(view, "#support-link-prompt")
    assert has_element?(view, "#support-send-hint", "Posts in Intercom as Dana W., then forwards 2 to triage.")
    refute has_element?(view, "#support-send-button[disabled]")
    assert has_element?(view, "#support-send-button[data-no-repeat] .pi-paper-plane-tilt-bold")
  end

  test "Send posts the reply once as the person and forwards to triage, then waits for Mark done", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result,
    user: user,
    link: link,
    tracked: tracked
  } do
    pass.(result)
    link.(user)
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")

    view
    |> form("#support-reply-form", %{"conversation" => %{"reply_text" => "Hi Marta,\n\nPassed on."}})
    |> render_change()

    assert %Conversation{reply_text: "Hi Marta,\n\nPassed on."} = Repo.get!(Conversation, conversation.id)

    Req.Test.allow(Rail.Intercom, self(), view.pid)

    Req.Test.expect(Rail.Intercom, fn conn ->
      assert %{method: "POST", request_path: "/conversations/" <> _reply} = conn
      assert ["Bearer ic-tok"] = Plug.Conn.get_req_header(conn, "authorization")
      Req.Test.json(conn, %{"type" => "conversation"})
    end)

    view |> element("#support-send-button", "Send reply & forward 2 to dev") |> render_click()

    assert has_element?(view, "#support-sent", "Sent by Dana Whitfield")
    assert has_element?(view, "#support-sent", "and forwarded 2 to dev")
    assert [%Thread{status: :waiting}] = Repo.all(Thread)

    view |> element("#mark-done-button") |> render_click()
    assert has_element?(view, "#support-done", "Marked done by Dana Whitfield")

    assert has_element?(
             view,
             "#support-done",
             "A new message from the customer, or #{tracked.identifier} reaching Done or Canceled, brings it back to Waiting."
           )

    assert has_element?(view, "#support-filter-done", "Done · 1")
  end

  test "a reply Intercom refuses says nothing went out", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result,
    user: user,
    link: link
  } do
    pass.(result)
    link.(user)
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    Req.Test.allow(Rail.Intercom, self(), view.pid)
    Req.Test.expect(Rail.Intercom, &Plug.Conn.send_resp(&1, 500, "{}"))

    view |> element("#support-send-button") |> render_click()

    assert has_element?(view, "#support-send-failed", "Intercom did not take the reply")
    assert %Conversation{reply_posted_at: nil} = Repo.get!(Conversation, conversation.id)
  end

  test "a forward that fails after the reply posted says so, and the retry only forwards", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result,
    user: user,
    link: link
  } do
    pass.(result)
    link.(user)
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    Req.Test.allow(Rail.Intercom, self(), view.pid)
    allow(Triage, self(), view.pid)
    Req.Test.expect(Rail.Intercom, &Req.Test.json(&1, %{"type" => "conversation"}))
    expect(Triage, :create_forwarded_thread, fn _scope, _conversation, _items -> {:error, :boom} end)

    view |> element("#support-send-button") |> render_click()

    assert has_element?(view, "#support-send-error", "Posted the reply in Intercom, but could not forward to triage.")
    assert has_element?(view, "#support-send-button", "Forward 2 to dev")
    assert has_element?(view, "[data-qa='support-item']", "Not forwarded yet")
    assert has_element?(view, "#support-send-hint", "The reply is already in Intercom.")
    assert has_element?(view, "#support-reply[readonly]")
    refute has_element?(view, "#mark-done-button")
    refute has_element?(view, "#support-send-failed")

    expect(Triage, :create_forwarded_thread, fn scope, conversation, items ->
      call_original(Triage, :create_forwarded_thread, [scope, conversation, items])
    end)

    view |> element("#support-send-button", "Forward 2 to dev") |> render_click()
    assert has_element?(view, "#support-sent", "and forwarded 2 to dev")
  end

  test "a failed pass keeps the draft, says why and can be tried again", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result
  } do
    pass.(result)
    expect(Tools, :run_agent, fn _role, _argv, _opts -> {:error, :timeout} end)
    {:ok, _drafting} = Support.draft_support_reply(system_scope(), conversation)
    :ok = Support.run_support_agent(conversation)

    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    assert has_element?(view, "#support-agent-error", "The agent did not finish.")
    assert has_element?(view, "#support-agent-error", "still running after 30 minutes")
    assert has_element?(view, "#support-send-hint", "The draft above is from the agent's last finished run.")
    assert has_element?(view, "#support-reply", "We've passed both on to the dev team.")

    view |> element("#try-again-button") |> render_click()
    assert has_element?(view, "#support-drafting")
    refute has_element?(view, "#support-agent-error")
  end

  test "a first pass that failed says no reply is drafted yet", %{conn: conn, conversation: conversation} do
    expect(Tools, :run_agent, fn _role, _argv, _opts -> {:error, :timeout} end)
    {:ok, _drafting} = Support.draft_support_reply(system_scope(), conversation)
    :ok = Support.run_support_agent(conversation)

    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    assert has_element?(view, "#support-agent-error", "The agent did not finish.")
    assert has_element?(view, "#support-send-hint", "The agent has not drafted a reply yet.")
  end

  test "the queue names only the workspaces of the projects in view", %{conn: conn, github_project: github_project} do
    unique = System.unique_integer([:positive])
    Req.Test.expect(Rail.Intercom, &Req.Test.json(&1, %{"app" => %{"id_code" => "other_#{unique}"}}))

    {:ok, _other} =
      Support.create_intercom_workspace(system_scope(), github_project, %{
        "name" => "Other Support #{unique}",
        "access_token" => "tok",
        "client_id" => "cid",
        "client_secret" => "sec"
      })

    {:ok, view, _html} = live(conn, ~p"/support")
    assert has_element?(view, "#support-workspaces", "Intercom · Dishbooks Support")
    refute render(view) =~ "Other Support"
  end

  test "a posted reply's form sent back unchanged, as a reconnect does, shows no error", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result,
    user: user,
    link: link
  } do
    pass.(result)
    link.(user)
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    Req.Test.allow(Rail.Intercom, self(), view.pid)
    allow(Triage, self(), view.pid)
    Req.Test.expect(Rail.Intercom, &Req.Test.json(&1, %{"type" => "conversation"}))
    expect(Triage, :create_forwarded_thread, fn _scope, _conversation, _items -> {:error, :boom} end)
    view |> element("#support-send-button") |> render_click()

    view
    |> form("#support-reply-form", %{
      "conversation" => %{"reply_text" => "Hi Marta,\r\n\r\nWe've passed both on to the dev team."}
    })
    |> render_change()

    refute has_element?(view, "#support-send-failed")
    assert has_element?(view, "#support-send-error", "Posted the reply in Intercom, but could not forward to triage.")

    view |> form("#support-reply-form", %{"conversation" => %{"reply_text" => "Changed"}}) |> render_change()
    assert has_element?(view, "#support-send-failed", "This reply is already being sent, or was sent.")
  end

  test "a chat message is added and starts the agent; a blank one is refused; typing survives a reload", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result
  } do
    pass.(result)
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")

    view |> form("#support-chat-form", %{"chat_message" => %{"text" => "Drop the"}}) |> render_change()
    send(view.pid, :reload)
    assert has_element?(view, "#support-chat-text", "Drop the")

    view |> form("#support-chat-form", %{"chat_message" => %{"text" => "   "}}) |> render_submit()
    assert has_element?(view, "#support-chat-form")
    refute has_element?(view, "#support-drafting")

    view |> form("#support-chat-form", %{"chat_message" => %{"text" => "Drop the workaround."}}) |> render_submit()

    assert has_element?(view, "[data-qa='support-chat-line']", "Dana Whitfield")
    assert has_element?(view, "[data-qa='support-chat-line']", "Drop the workaround.")
    assert has_element?(view, "#support-drafting")
    refute has_element?(view, "#support-chat-text", "Drop the")
  end

  test "a picture alone goes to the agent and shows in the chat; a file that is not one comes back out", %{
    conn: conn,
    conversation: %{id: conversation_id},
    pass: pass,
    result: result
  } do
    pass.(result)
    bucket = stub_bucket()
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation_id}")

    view
    |> file_input("#support-chat-form", :chat_images, [%{name: "notes.txt", content: "hi", type: "text/plain"}])
    |> render_upload("notes.txt")

    view |> form("#support-chat-form") |> render_change(%{"_target" => ["chat_images"]})

    assert has_element?(view, "#support-chat-image-error", "notes.txt is not a PNG, JPEG, GIF or WebP picture.")
    refute has_element?(view, "#support-chat-attachments")

    picture =
      file_input(view, "#support-chat-form", :chat_images, [
        %{name: "shot.png", content: "png bytes", type: "image/png"}
      ])

    render_upload(picture, "shot.png")
    view |> form("#support-chat-form") |> render_change(%{"_target" => ["chat_images"]})
    assert has_element?(view, "#support-chat-attachments [data-qa='image-chip']")
    refute has_element?(view, "#support-chat-image-error")

    view |> form("#support-chat-form", %{"chat_message" => %{"text" => ""}}) |> render_submit()

    assert [%ChatMessage{text: "", images: [file]}] = Repo.all(from c in ChatMessage, where: c.author == :person)
    assert bucket_objects(bucket)["chats/support/#{conversation_id}/#{file}"] == {"image/png", "png bytes"}

    assert has_element?(
             view,
             "[data-qa='support-chat-line-images'] img[src='/support/#{conversation_id}/chat-images/#{file}']"
           )

    refute has_element?(view, "#support-chat-attachments")
    assert has_element?(view, "#support-drafting")
  end

  test "a picture waiting in the box is taken out by its remove button", %{conn: conn, conversation: conversation} do
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")

    view
    |> file_input("#support-chat-form", :chat_images, [%{name: "shot.png", content: "png", type: "image/png"}])
    |> render_upload("shot.png")

    view |> element("#support-chat-attachments [data-qa='image-chip-remove']") |> render_click()
    refute has_element?(view, "#support-chat-attachments")
  end

  test "a rule the agent proposes takes the chat form's place on an open tab, and Approve brings the form back", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result,
    user: %{id: user_id}
  } do
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    assert has_element?(view, "#support-chat-form")

    rule = %{
      "key" => "print",
      "title" => "Never offer printing for export",
      "rule" => "Never suggest printing a recipe as a workaround for exporting it.",
      "why" => "The print layout leaves out ingredient costs.",
      "kind" => "product"
    }

    pass.(Map.put(result, "rules", [rule]))
    [%LearningProposal{id: id, learning_id: draft_id}] = Repo.all(LearningProposal)

    eventually(fn -> assert has_element?(view, "#support-rule-#{id}") end, 4_000)
    assert has_element?(view, "#support-chat-composer #support-rule-hint", "Approve or reject this rule to keep chatting")
    refute has_element?(view, "#support-rule-hint", "1 of")
    assert has_element?(view, "#support-rule-#{id}", "New rule")
    assert has_element?(view, "#support-rule-#{id} [data-qa='learning-kind']", "Product")
    assert has_element?(view, "#support-rule-#{id}", "Triage")
    assert has_element?(view, "#support-rule-#{id}", "Never suggest printing a recipe as a workaround for exporting it.")
    assert has_element?(view, "#support-rule-#{id}", "The print layout leaves out ingredient costs.")
    refute has_element?(view, "#support-chat-form")
    assert has_element?(view, "[data-qa='support-chat-line']", "Proposed a rule")

    view |> element("#approve-rule-#{id}") |> render_click()

    assert has_element?(view, "#support-chat-form")
    refute has_element?(view, "#support-chat-composer")
    assert has_element?(view, "[data-qa='support-chat-line']", "Proposed a rule · Approved by Dana Whitfield")
    assert %Learning{status: :active, roles: [:triage], approved_by_id: ^user_id} = Repo.get!(Learning, draft_id)
  end

  test "rules wait one at a time, oldest first, and Reject records who rejected it", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result
  } do
    rules = [
      %{"key" => "print", "title" => "No printing", "rule" => "Never offer printing.", "kind" => "product"},
      %{"key" => "pdf", "title" => "No PDF", "rule" => "Never offer a PDF export.", "kind" => "product"}
    ]

    pass.(Map.put(result, "rules", rules))

    [%LearningProposal{id: first_id, learning_id: draft_id}, %LearningProposal{id: second_id}] =
      Repo.all(from p in LearningProposal, order_by: [asc: p.inserted_at, asc: p.id])

    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    assert has_element?(view, "#support-rule-hint", "Approve or reject this rule to keep chatting · 1 of 2")
    assert has_element?(view, "#support-rule-#{first_id}")
    refute has_element?(view, "#support-rule-#{second_id}")

    view |> element("#reject-rule-#{first_id}") |> render_click()

    assert has_element?(view, "#support-rule-#{second_id}")
    refute has_element?(view, "#support-rule-hint", "1 of")
    assert has_element?(view, "[data-qa='support-chat-line']", "Proposed 2 rules · Rejected by Dana Whitfield")
    assert %Learning{status: :proposed} = Repo.get!(Learning, draft_id)
  end

  test "a second tab's Approve on a rule already decided changes nothing and shows the first decision", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result
  } do
    rule = %{"key" => "print", "title" => "No printing", "rule" => "Never offer printing.", "kind" => "product"}
    pass.(Map.put(result, "rules", [rule]))
    [%LearningProposal{id: id}] = Repo.all(LearningProposal)

    {:ok, first, _html} = live(conn, ~p"/support/#{conversation.id}")
    {:ok, second, _html} = live(conn, ~p"/support/#{conversation.id}")

    first |> element("#reject-rule-#{id}") |> render_click()
    second |> element("#approve-rule-#{id}") |> render_click()

    assert %LearningProposal{status: :rejected} = Repo.get!(LearningProposal, id)
    assert has_element?(second, "#support-chat-form")
    assert has_element?(second, "[data-qa='support-chat-line']", "Proposed a rule · Rejected by Dana Whitfield")
    refute has_element?(second, "#support-send-failed")
  end

  test "Approve and Reject wait on the agent, and Send and Mark done do not wait on the rule", %{
    conn: conn,
    conversation: conversation,
    pass: pass,
    result: result,
    user: user,
    link: link
  } do
    rule = %{"key" => "print", "title" => "No printing", "rule" => "Never offer printing.", "kind" => "product"}
    pass.(Map.put(result, "rules", [rule]))
    [%LearningProposal{id: id}] = Repo.all(LearningProposal)
    {:ok, _drafting} = Support.draft_support_reply(system_scope(), conversation)
    link.(user)

    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    assert has_element?(view, "#approve-rule-#{id}[disabled]")
    assert has_element?(view, "#reject-rule-#{id}[disabled]")

    render_click(view, "approve_rule", %{"id" => id})
    assert %LearningProposal{status: :pending} = Repo.get!(LearningProposal, id)
    assert has_element?(view, "#support-rule-#{id}")

    Repo.update_all(Conversation, set: [drafting_since: nil])
    send(view.pid, :reload)
    refute has_element?(view, "#approve-rule-#{id}[disabled]")

    Req.Test.allow(Rail.Intercom, self(), view.pid)
    Req.Test.expect(Rail.Intercom, &Req.Test.json(&1, %{"type" => "conversation"}))
    view |> element("#support-send-button") |> render_click()
    assert has_element?(view, "#support-sent", "Sent by Dana Whitfield")

    view |> element("#mark-done-button") |> render_click()
    assert has_element?(view, "#support-done", "Marked done by Dana Whitfield")

    {:ok, reopened, _html} = live(conn, ~p"/support/#{conversation.id}?filter=done")
    assert has_element?(reopened, "#support-chat-composer #support-rule-#{id}")
    refute has_element?(reopened, "#support-chat-form")
  end

  test "a chat from a tab that has lost the project finds the conversation gone", %{
    conn: conn,
    conversation: conversation,
    user: user
  } do
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")

    :sys.replace_state(view.pid, fn state ->
      put_in(state.socket.assigns.current_scope, Scope.for_user(%{user | project_ids: []}))
    end)

    view |> form("#support-chat-form", %{"chat_message" => %{"text" => "Anything?"}}) |> render_submit()
    assert has_element?(view, "#support-no-conversation")
  end

  test "Mark done from the no-draft state, and an import closed in Intercom reads as such", %{
    conn: conn,
    conversation: conversation,
    workspace: workspace,
    payload: payload
  } do
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    assert has_element?(view, "#support-badge", "1")
    view |> element("#mark-done-button") |> render_click()
    assert has_element?(view, "#support-done", "Marked done by Dana Whitfield")
    refute has_element?(view, "#support-badge")

    closed = %{payload | "id" => "closed#{conversation.id}", "state" => "closed"}
    Req.Test.expect(Rail.Intercom, &Req.Test.json(&1, closed))
    {:ok, imported} = Support.sync_intercom_conversation(workspace, closed["id"], imported: true)

    {:ok, view, _html} = live(conn, ~p"/support/#{imported.id}?filter=done")
    assert has_element?(view, "#support-done", "Closed in Intercom before it was imported.")
  end

  test "another page's Support badge counts what waits and follows changes without a reload", %{
    conn: conn,
    user: user,
    conversation: conversation
  } do
    {:ok, view, _html} = live(conn, ~p"/triage")
    assert has_element?(view, "#support-badge", "1")

    {:ok, _done} = Support.mark_support_done(Scope.for_user(user), conversation)
    Phoenix.PubSub.broadcast(Rail.PubSub, "support", {:support_changed, conversation.id})
    assert has_element?(view, "#support-badge", "1")

    eventually(fn -> refute has_element?(view, "#support-badge") end, 3_000)

    send(view.pid, {:triage_changed, "thr_elsewhere"})
    assert has_element?(view, "#triage-page")
  end

  test "a tester gets no Support badge while a conversation waits, and a change does not reach the page", %{
    conn: conn,
    user: user,
    conversation: conversation
  } do
    {:ok, _user} = Users.update_user(system_scope(), user, %{roles: [:tester]})

    {:ok, view, _html} = live(conn, ~p"/testing")
    refute has_element?(view, "#nav-support")
    refute has_element?(view, "#support-badge")

    Phoenix.PubSub.broadcast(Rail.PubSub, "support", {:support_changed, conversation.id})
    refute :sys.get_state(view.pid).socket.assigns.support_recount_scheduled
  end

  test "an open page shows a new customer message after a sync, without a reload", %{
    conn: conn,
    conversation: conversation,
    workspace: workspace,
    payload: payload
  } do
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    send(view.pid, {:unrelated, 1})

    newer = %{
      "id" => "p5",
      "part_type" => "comment",
      "created_at" => 1_790_000_900,
      "body" => "<p>The sesame thing also shows on the menu card.</p>",
      "author" => %{"type" => "user", "name" => "Marta Kowalczyk"}
    }

    payload =
      payload
      |> Map.put("updated_at", 1_790_000_900)
      |> update_in(["conversation_parts", "conversation_parts"], &List.insert_at(&1, -1, newer))

    Req.Test.expect(Rail.Intercom, &Req.Test.json(&1, payload))
    {:ok, _synced} = Support.sync_intercom_conversation(workspace, payload["id"])
    send(view.pid, {:intercom_workspace_changed, workspace.id})

    eventually(fn -> assert has_element?(view, "#support-conversation", "also shows on the menu card") end, 4_000)
    assert has_element?(view, "#support-conversation", "6 messages")
  end

  test "someone with no name reads by login, and a person no longer in Rail reads as support", %{
    conn: conn,
    conversation: conversation,
    project: project,
    pass: pass,
    result: result,
    link: link
  } do
    pass.(result)
    unique = System.unique_integer([:positive])

    {:ok, nameless} =
      Users.register_oauth_user(%{github_id: "nn_#{unique}", login: "nn_#{unique}", email: "nn_#{unique}@x.com"})

    {:ok, nameless} = Users.update_user(system_scope(), nameless, %{project_ids: [project.id]})
    nameless = link.(nameless)
    scope = Scope.for_user(nameless)

    {:ok, _line} = Support.send_support_chat(scope, conversation, %{"text" => "Shorter, please."})
    Repo.update_all(Conversation, set: [drafting_since: nil])
    Req.Test.expect(Rail.Intercom, &Req.Test.json(&1, %{"type" => "conversation"}))
    {:ok, _sent} = Support.send_support_reply(scope, conversation)
    [%Thread{id: thread_id}] = Repo.all(Thread)

    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    assert has_element?(view, "#support-sent", "Sent by nn_#{unique}")
    assert has_element?(view, "[data-qa='support-chat-line']", "nn_#{unique}")

    {:ok, triage, _html} = live(conn, ~p"/triage/#{thread_id}")
    assert has_element?(triage, "#triage-source", "Intercom · forwarded by nn_#{unique}")

    Repo.delete!(nameless)

    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    assert has_element?(view, "#support-sent", "Sent by someone")
    assert has_element?(view, "[data-qa='support-chat-line']", "Support")

    {:ok, triage, _html} = live(conn, ~p"/triage/#{thread_id}")
    assert has_element?(triage, "#triage-source", "Intercom · forwarded by support")
    assert has_element?(triage, "#triage-row-#{thread_id}", "Forwarded by support")
  end

  test "the message box sends to the customer while the agent drafts, leaves the draft alone and clears", %{
    conn: conn,
    conversation: conversation,
    user: user,
    link: link
  } do
    link.(user)
    {:ok, _drafting} = Support.draft_support_reply(system_scope(), conversation)
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")

    assert has_element?(view, "#support-messages[phx-hook='ChatAutoscroll'][data-run-id='#{conversation.id}']")
    assert has_element?(view, "#support-drafting")
    assert has_element?(view, ~s(#support-message-text[placeholder="Message Marta Kowalczyk in Intercom as Dana W."]))
    refute has_element?(view, "#support-message-text[disabled]")
    assert has_element?(view, "#support-message-text[data-external]")
    assert has_element?(view, "#support-reply[data-external]")
    refute has_element?(view, "#support-message-send[phx-disable-with]")
    assert has_element?(view, "#support-message-send .pi-paper-plane-tilt-bold")

    view |> form("#support-message-form", %{"support_message" => %{"text" => "One more thing"}}) |> render_change()
    send(view.pid, :reload)
    assert has_element?(view, "#support-message-text", "One more thing")

    Req.Test.allow(Rail.Intercom, self(), view.pid)

    Req.Test.expect(Rail.Intercom, fn conn ->
      assert %{method: "POST", request_path: "/conversations/" <> _reply} = conn
      assert ["Bearer ic-tok"] = Plug.Conn.get_req_header(conn, "authorization")
      assert %{"body" => "<p>One more thing</p>"} = conn |> Req.Test.raw_body() |> Jason.decode!()
      Req.Test.json(conn, %{"type" => "conversation"})
    end)

    view |> form("#support-message-form", %{"support_message" => %{"text" => "One more thing"}}) |> render_submit()

    refute has_element?(view, "#support-message-text", "One more thing")
    refute has_element?(view, "#support-message-failed")
    assert has_element?(view, "#support-drafting")
    assert %Conversation{drafting_since: %DateTime{}, reply_posted_at: nil} = Repo.get!(Conversation, conversation.id)
  end

  test "a message Intercom refuses keeps the text and says nothing went out; a blank one says to write one", %{
    conn: conn,
    conversation: conversation,
    user: user,
    link: link
  } do
    link.(user)
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    Req.Test.allow(Rail.Intercom, self(), view.pid)
    Req.Test.expect(Rail.Intercom, &Plug.Conn.send_resp(&1, 500, "{}"))

    view |> form("#support-message-form", %{"support_message" => %{"text" => "Hi Marta"}}) |> render_submit()

    assert has_element?(view, "#support-message-failed", "Intercom did not take the message, so nothing was sent.")
    assert has_element?(view, "#support-message-text", "Hi Marta")

    view |> form("#support-message-form", %{"support_message" => %{"text" => "  "}}) |> render_submit()
    assert has_element?(view, "#support-message-failed", "Write a message first.")
  end

  test "unlinked, the message box is off with a prompt to link, and a send says why", %{
    conn: conn,
    conversation: conversation
  } do
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")

    assert has_element?(view, "#support-message-text[disabled]")
    assert has_element?(view, "#support-message-send[disabled]")
    assert has_element?(view, "#support-message-link-prompt", "Link your Intercom account to message Marta Kowalczyk")
    assert has_element?(view, ~s(#support-message-link-intercom[href="/settings/connected-accounts"]))

    render_submit(view, "send_message", %{"support_message" => %{"text" => "Hi"}})
    assert has_element?(view, "#support-message-failed", "Link your Intercom account to send this as yourself.")
  end

  test "an image opens enlarged over the page, stays put at either end and closes", %{
    conn: conn,
    conversation: conversation
  } do
    %Message{id: message_id} = Repo.get_by!(Message, conversation_id: conversation.id, external_id: "p2")
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")

    render_hook(view, "step_image", %{"direction" => "next"})
    refute has_element?(view, "#support-image-view")

    view |> element("#support-image-#{message_id}-0") |> render_click()

    assert has_element?(view, "#support-image-view [role='dialog'][aria-label='allergen-sheet.png']")
    assert has_element?(view, "#support-image-name", "allergen-sheet.png")
    assert has_element?(view, ~s(#support-image-original[href="https://downloads.intercomcdn.com/sheet.png"]))
    refute has_element?(view, "#support-image-previous")

    for {event, params} <- [
          {"step_image", %{"direction" => "next"}},
          {"step_image", %{"direction" => "previous"}},
          {"image_key", %{"key" => "ArrowRight"}},
          {"image_key", %{"key" => "ArrowLeft"}},
          {"image_key", %{"key" => "Enter"}}
        ] do
      render_hook(view, event, params)
      assert has_element?(view, "#support-image-name", "allergen-sheet.png")
    end

    send(view.pid, :reload)
    assert has_element?(view, "#support-image-view")

    view |> element("#support-image-close") |> render_click()
    refute has_element?(view, "#support-image-view")

    render_hook(view, "open_image", %{"message_id" => "smg_gone", "index" => "0"})
    refute has_element?(view, "#support-image-view")
  end

  test "the conversation's tickets show under its title, opening the ticket for a dev and plain for Support only", %{
    conn: conn,
    conversation: conversation,
    project: project,
    pass: pass,
    result: result,
    tracked: tracked,
    user: user
  } do
    pass.(result)

    {:ok, created} =
      Issues.create_issue(system_scope(), project, %{
        origin: :triage,
        title: "The allergen sheet lists sesame",
        support_conversation_id: conversation.id
      })

    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")

    assert has_element?(view, "#support-tickets", "Tickets")

    assert has_element?(
             view,
             ~s(a#support-ticket-#{tracked.identifier}[href="/issues/#{tracked.identifier}"][title="#{tracked.title}"]),
             "A recipe scales from an event's covers"
           )

    assert has_element?(view, "#support-ticket-#{tracked.identifier}", "· Todo")
    assert has_element?(view, "#support-ticket-#{tracked.identifier} .pi-circle")
    assert has_element?(view, "a#support-ticket-#{created.identifier}", "The allergen sheet lists sesame")
    assert view |> element("#support-tickets") |> render() =~ ~r/#{tracked.identifier}.*#{created.identifier}/s

    {:ok, support_only} = Users.update_user(system_scope(), user, %{roles: [:support]})
    {:ok, view, _html} = live(log_in_user(build_conn(), support_only), ~p"/support/#{conversation.id}")

    assert has_element?(view, "span#support-ticket-#{tracked.identifier}", "A recipe scales from an event's covers")
    assert has_element?(view, "span#support-ticket-#{created.identifier}", "· Todo")
    refute has_element?(view, "#support-tickets a")
  end

  test "an open page follows its tickets' statuses and new tickets, and not another ticket's", %{
    conn: conn,
    conversation: conversation,
    project: project,
    pass: pass,
    result: result,
    tracked: tracked
  } do
    pass.(result)
    {:ok, unrelated} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Unrelated"})
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    assert has_element?(view, "#support-ticket-#{tracked.identifier}", "· Todo")

    {:ok, _review} =
      Issues.set_issue_status(system_scope(), unrelated, %{id: "in_review", name: "In Review", state: :in_review})

    render(view)
    refute :sys.get_state(view.pid).socket.assigns.reload_scheduled

    {:ok, _review} =
      Issues.set_issue_status(system_scope(), tracked, %{id: "in_review", name: "In Review", state: :in_review})

    render(view)
    assert :sys.get_state(view.pid).socket.assigns.reload_scheduled
    send(view.pid, :reload)
    assert has_element?(view, "#support-ticket-#{tracked.identifier}", "· In Review")
    assert has_element?(view, "#support-ticket-#{tracked.identifier} .pi-circle-half-tilt-fill")

    send(view.pid, {:triage_changed, "tth_forwarded"})
    assert :sys.get_state(view.pid).socket.assigns.reload_scheduled
  end

  test "a ticket that finished brings the conversation back to Waiting, and the draft says which", %{
    conn: conn,
    conversation: conversation,
    project: project,
    pass: pass,
    result: result,
    tracked: tracked,
    user: user
  } do
    pass.(result)

    {:ok, created} =
      Issues.create_issue(system_scope(), project, %{
        origin: :triage,
        title: "The allergen sheet lists sesame",
        support_conversation_id: conversation.id
      })

    {:ok, _done} = Support.mark_support_done(Scope.for_user(user), conversation)
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}")
    assert has_element?(view, "#support-filter-done", "Done · 1")

    {:ok, _canceled} =
      Issues.set_issue_status(system_scope(), tracked, %{id: "canceled", name: "Canceled", state: :canceled})

    render(view)
    assert :sys.get_state(view.pid).socket.assigns.reload_scheduled
    send(view.pid, :reload)

    assert has_element?(view, "#support-filter-done", "Done · 0")
    assert has_element?(view, "#support-filter-drafting", "Drafting · 1")
    assert has_element?(view, "#support-reopened .pi-x-circle-fill")

    assert has_element?(
             view,
             "#support-reopened",
             "#{tracked.identifier} is canceled. The conversation is back in Waiting for a follow-up."
           )

    assert has_element?(view, "#support-ticket-#{tracked.identifier}", "· Canceled")

    {:ok, _done} = Issues.set_issue_status(system_scope(), created, %{id: "done", name: "Done", state: :done})
    send(view.pid, :reload)

    assert has_element?(view, "#support-reopened .pi-check-circle-fill")

    assert has_element?(
             view,
             "#support-reopened",
             "#{tracked.identifier} is canceled and #{created.identifier} is done."
           )
  end

  test "a Done conversation names the open tickets that would bring it back", %{
    conn: conn,
    conversation: conversation,
    project: project,
    pass: pass,
    result: result,
    tracked: tracked,
    user: user
  } do
    pass.(result)
    scope = Scope.for_user(user)
    {:ok, _done} = Support.mark_support_done(scope, conversation)
    {:ok, view, _html} = live(conn, ~p"/support/#{conversation.id}?filter=done")

    assert has_element?(
             view,
             "#support-done",
             "A new message from the customer, or #{tracked.identifier} reaching Done or Canceled, brings it back to Waiting."
           )

    {:ok, created} =
      Issues.create_issue(system_scope(), project, %{
        origin: :triage,
        title: "The allergen sheet lists sesame",
        support_conversation_id: conversation.id
      })

    render(view)
    assert :sys.get_state(view.pid).socket.assigns.reload_scheduled
    send(view.pid, :reload)

    assert has_element?(
             view,
             "#support-done",
             "A new message from the customer, or #{tracked.identifier} or #{created.identifier} reaching Done or Canceled, brings it back to Waiting."
           )

    {:ok, _done} = Issues.set_issue_status(system_scope(), tracked, %{id: "done", name: "Done", state: :done})
    {:ok, _done} = Issues.set_issue_status(system_scope(), created, %{id: "done", name: "Done", state: :done})
    Repo.update_all(Conversation, set: [drafting_since: nil])
    {:ok, _done} = Support.mark_support_done(scope, conversation)
    send(view.pid, :reload)

    assert has_element?(view, "#support-done", "A new message from the customer brings it back to Waiting.")
  end
end
