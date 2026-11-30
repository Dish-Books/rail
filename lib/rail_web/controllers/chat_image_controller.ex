defmodule RailWeb.ChatImageController do
  use RailWeb, :controller

  alias Rail.ChatImages
  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Scope
  alias Rail.Support
  alias Rail.Support.Schemas.Conversation
  alias Rail.Triage
  alias Rail.Triage.Schemas.Thread

  def issue(conn, %{"id" => id, "name" => name}) do
    with {:ok, %Issue{} = issue} <- Issues.get_issue(id, preload: []),
         true <- Scope.can_access_project?(conn.assigns.current_scope, issue.project_id) do
      send_image(conn, Issue.chat_scratch_path(issue), name)
    else
      _missing -> send_resp(conn, 404, "Not found")
    end
  end

  def support(conn, %{"id" => id, "name" => name}) do
    case Support.get_support_conversation(conn.assigns.current_scope, id) do
      {:ok, %Conversation{} = conversation} -> send_image(conn, Conversation.scratch_path(conversation), name)
      {:error, :not_found} -> send_resp(conn, 404, "Not found")
    end
  end

  def triage(conn, %{"id" => id, "name" => name}) do
    case Triage.get_triage_thread(conn.assigns.current_scope, id) do
      {:ok, %Thread{} = thread} -> send_image(conn, Thread.scratch_path(thread), name)
      {:error, :not_found} -> send_resp(conn, 404, "Not found")
    end
  end

  defp send_image(conn, scratch_path, name) do
    case ChatImages.find(scratch_path, name) do
      {:ok, path, content_type} ->
        conn
        |> put_resp_content_type(content_type, nil)
        # A teammate uploaded the file, so it must not run script as Rail when opened on its own.
        |> put_resp_header("x-content-type-options", "nosniff")
        |> put_resp_header("content-security-policy", "sandbox")
        |> put_resp_header("cache-control", "private, max-age=86400")
        |> send_file(200, path)

      :error ->
        send_resp(conn, 404, "Not found")
    end
  end
end
