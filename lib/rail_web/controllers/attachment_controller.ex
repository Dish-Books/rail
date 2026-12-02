defmodule RailWeb.AttachmentController do
  use RailWeb, :controller

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Scope

  def show(conn, %{"task_id" => task_id, "name" => name}) do
    with {:ok, %Task{} = task} <- Pipeline.get_task(task_id),
         true <- Scope.can_access_project?(conn.assigns.current_scope, task.project_id),
         {:ok, content_type, body} <- Pipeline.get_attachment(task, name) do
      conn
      |> put_resp_content_type(content_type, nil)
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("content-security-policy", "sandbox")
      |> put_resp_header("cache-control", "private, max-age=86400")
      |> send_resp(200, body)
    else
      _missing -> send_resp(conn, 404, "Not found")
    end
  end
end
