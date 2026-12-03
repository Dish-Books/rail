defmodule RailWeb.ScreenController do
  use RailWeb, :controller

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Scope
  alias Rail.Storage

  def show(conn, %{"task_id" => task_id, "key" => key}) do
    platform = Enum.find([:ios, :android], &String.starts_with?(key, "#{&1}-"))

    with {:ok, %Task{} = task} <- Pipeline.get_task(task_id),
         true <- Scope.can_access_project?(conn.assigns.current_scope, task.project_id),
         screens =
           Pipeline.list_screens(task) ++ if(platform, do: Pipeline.list_screens(task, platform: platform), else: []),
         %{file: file} <- Enum.find(screens, &(&1.key == key)),
         {:ok, _content_type, picture} <- Storage.get_object(Task.qa_picture_key(task, file)) do
      conn
      |> put_resp_content_type("image/jpeg", nil)
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("cache-control", "private, no-cache")
      |> send_resp(200, picture)
    else
      _missing -> send_resp(conn, 404, "Not found")
    end
  end
end
