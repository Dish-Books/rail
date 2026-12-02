defmodule RailWeb.DesignController do
  @moduledoc """
  Serves a design option's page and screenshot out of Rail's bucket.

  Only an option the designer saved is served, so a key is never a path. The page is the agent's own HTML, so it is
  served sandboxed without Rail's origin: it can run the scripts a mockup needs and reach nothing of Rail's. Nothing
  is kept, so a revision is never shadowed by an earlier one.

  The picked design's frame asks with `comments=1`, which adds the overlay that comments on elements.

  Pages link Rail's kit by its local address so the agent's screenshot reaches it, and are served with that
  address pointing at Rail's own origin instead.
  """
  use RailWeb, :controller

  alias Rail.Pipeline
  alias Rail.Scope

  def show(conn, %{"task_id" => task_id, "key" => key} = params) do
    case design_file(conn, task_id, key, :page) do
      {:ok, html} ->
        html = String.replace(html, "http://localhost:#{RailWeb.Endpoint.config(:http)[:port]}/design-kit", "/design-kit")
        html = Regex.replace(~r{file://[^"'\s]*/design-kit}, html, "/design-kit")
        html = if params["comments"] == "1", do: html <> overlay_tag(), else: html

        conn
        |> put_resp_header("content-security-policy", "sandbox allow-scripts")
        |> put_resp_header("cache-control", "private, no-store")
        |> put_resp_content_type("text/html")
        |> send_resp(200, html)

      _missing ->
        send_resp(conn, 404, "Not found")
    end
  end

  def screenshot(conn, %{"task_id" => task_id, "key" => key}) do
    case design_file(conn, task_id, key, :screenshot) do
      {:ok, png} ->
        conn
        |> put_resp_content_type("image/png")
        |> put_resp_header("cache-control", "private, no-cache")
        |> send_resp(200, png)

      _missing ->
        send_resp(conn, 404, "Not found")
    end
  end

  defp overlay_tag, do: ~s(<script src="#{~p"/assets/design_overlay.js"}" data-rail-overlay></script>\n)

  defp design_file(conn, task_id, key, kind) do
    with {:ok, task} <- Pipeline.get_task(task_id),
         true <- Scope.can_access_project?(conn.assigns.current_scope, task.project_id) do
      Pipeline.get_design_file(task, key, kind)
    end
  end
end
