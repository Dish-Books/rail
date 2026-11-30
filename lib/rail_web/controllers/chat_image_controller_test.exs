defmodule RailWeb.ChatImageControllerTest do
  use RailWeb.ConnCase, async: true

  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Repo
  alias Rail.Scope
  alias Rail.Support
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Schemas.IntercomWorkspace
  alias Rail.Triage
  alias Rail.Triage.Schemas.Thread
  alias Rail.Users

  setup %{conn: conn, project: project} do
    %{project: triage_project} = triage_project()
    %{workspace: slack, channel: channel} = connect_slack_channel(triage_project)
    {:ok, thread} = Triage.handle_slack_event(slack, slack_message_event(channel, %{}))
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "A picture in the chat"})
    unique = System.unique_integer([:positive])

    intercom =
      Repo.insert!(%IntercomWorkspace{
        project_id: project.id,
        name: "Acme Support",
        external_id: "app_#{unique}",
        access_token: "tok",
        client_id: "cid",
        client_secret: "secret"
      })

    conversation =
      Repo.insert!(%Conversation{
        project_id: project.id,
        intercom_workspace_id: intercom.id,
        external_id: "c#{unique}",
        intercom_updated_at: DateTime.utc_now()
      })

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "chat_image_#{unique}",
        login: "chat_image_#{unique}",
        email: "chat_image_#{unique}@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id, triage_project.id]})
    scope = Scope.for_user(user)
    picture = [%{name: "shot.png", data: "png bytes"}]

    {:ok, %{images: [issue_file]}} = Issues.send_issue_chat(scope, issue, %{}, picture)
    {:ok, %{images: [support_file]}} = Support.send_support_chat(scope, conversation, %{}, picture)
    {:ok, %{images: [triage_file]}} = Triage.send_triage_chat(scope, thread, %{}, picture)

    on_exit(fn ->
      for dir <- [Issue.chat_scratch_path(issue), Conversation.scratch_path(conversation), Thread.scratch_path(thread)],
          do: File.rm_rf(dir)
    end)

    %{
      conn: log_in_user(conn, user),
      user: user,
      paths: [
        ~p"/issues/#{issue.id}/chat-images/#{issue_file}",
        ~p"/support/#{conversation.id}/chat-images/#{support_file}",
        ~p"/triage/#{thread.id}/chat-images/#{triage_file}"
      ],
      ids: %{issue: issue.id, support: conversation.id, triage: thread.id}
    }
  end

  test "serves a picture sent in each chat, typed by its extension, never sniffed and never run", %{
    conn: conn,
    paths: paths
  } do
    for path <- paths do
      conn = get(conn, path)

      assert response(conn, 200) == "png bytes"
      assert ["image/png"] = get_resp_header(conn, "content-type")
      assert ["nosniff"] = get_resp_header(conn, "x-content-type-options")
      assert ["sandbox"] = get_resp_header(conn, "content-security-policy")
    end
  end

  # Only a name in the shape a send writes is read, so the worst an invented one gets is a 404.
  test "serves nothing a send did not write", %{conn: conn, ids: ids} do
    for prefix <- ["/issues/#{ids.issue}", "/support/#{ids.support}", "/triage/#{ids.triage}"] do
      assert conn |> get("#{prefix}/chat-images/#{Ecto.UUID.generate()}.png") |> response(404)
      assert conn |> get("#{prefix}/chat-images/..%2F..%2Fchat.md") |> response(404)
      assert conn |> get("#{prefix}/chat-images/notes.txt") |> response(404)
    end

    assert conn |> get(~p"/issues/iss_missing/chat-images/#{"#{Ecto.UUID.generate()}.png"}") |> response(404)
  end

  test "serves nothing from a project the reader cannot open", %{conn: conn, user: user, paths: paths} do
    {:ok, _outsider} = Users.update_user(system_scope(), user, %{project_ids: []})

    for path <- paths, do: assert(conn |> get(path) |> response(404))
  end
end
