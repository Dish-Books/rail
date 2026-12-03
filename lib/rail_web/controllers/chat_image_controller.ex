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
      send_image(conn, :issue, issue.id, name)
    else
      _missing -> send_resp(conn, 404, "Not found")
    end
  end

  def support(conn, %{"id" => id, "name" => name}) do
    case Support.get_support_conversation(conn.assigns.current_scope, id) do
      {:ok, %Conversation{} = conversation} -> send_image(conn, :support, conversation.id, name)
      {:error, :not_found} -> send_resp(conn, 404, "Not found")
    end
  end

  def triage(conn, %{"id" => id, "name" => name}) do
    case Triage.get_triage_thread(conn.assigns.current_scope, id) do
      {:ok, %Thread{} = thread} -> send_image(conn, :triage, thread.id, name)
      {:error, :not_found} -> send_resp(conn, 404, "Not found")
    end
  end

  defp send_image(conn, kind, id, name) do
    case ChatImages.find(kind, id, name) do
      {:ok, content_type, body} ->
        conn
        |> put_resp_content_type(content_type, nil)
        |> put_resp_header("x-content-type-options", "nosniff")
        |> put_resp_header("content-security-policy", "sandbox")
        |> put_resp_header("cache-control", "private, max-age=86400")
        |> send_resp(200, body)

      :error ->
        send_resp(conn, 404, "Not found")
    end
  end
end
