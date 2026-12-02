defmodule RailWeb.DemoController do
  @moduledoc """
  Serves the video Review's demo recorder recorded, out of Rail's bucket.

  One video per task and platform, and its key is the demo row's, so nothing here
  takes a path from the URL. The worst a caller can do with an id that is not a
  task is get a 404.

  Range requests are answered because a video element asks for them. A player
  handed the whole file plays it from the start and nothing else - no seeking, no
  jumping to the beat somebody clicked - and the beats are half the point of the
  panel.
  """
  use RailWeb, :controller

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Scope
  alias Rail.Storage

  def video(conn, %{"task_id" => task_id} = params) do
    platform = Map.get(%{"ios" => :ios, "android" => :android}, params["platform"])

    with {:ok, %Task{} = task} <- Pipeline.get_task(task_id),
         true <- Scope.can_access_project?(conn.assigns.current_scope, task.project_id),
         %Demo{video: "" <> key} <- Pipeline.get_demo(task, platform),
         {:ok, _content_type, video} <- Storage.get_object(key) do
      send_video(conn, video)
    else
      _missing -> send_resp(conn, 404, "Not found")
    end
  end

  defp send_video(conn, video) do
    size = byte_size(video)

    conn =
      conn
      |> put_resp_content_type("video/webm")
      |> put_resp_header("accept-ranges", "bytes")
      |> put_resp_header("cache-control", "private, no-cache")

    case requested_range(get_req_header(conn, "range"), size) do
      {first, last} ->
        conn
        |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
        |> send_video_part(206, binary_part(video, first, last - first + 1))

      nil ->
        send_video_part(conn, 200, video)
    end
  end

  defp send_video_part(conn, status, body) do
    send_resp(conn, status, body)
  rescue
    # coveralls-ignore-next-line (a player hanging up mid-response, which only a real socket does)
    _hung_up in Bandit.TransportError -> %{conn | status: status, state: :sent}
  end

  defp requested_range(["bytes=" <> requested], size) do
    case String.split(requested, "-") do
      [first, ""] -> bounded(first, size - 1, size)
      [first, last] -> bounded(first, last, size)
      _unreadable -> nil
    end
  end

  defp requested_range(_no_range, _size), do: nil

  defp bounded(first, last, size) do
    with {first, ""} <- Integer.parse(to_string(first)),
         {last, ""} <- Integer.parse(to_string(last)),
         true <- first >= 0 and first <= last and first < size do
      {first, min(last, size - 1)}
    else
      _unusable -> nil
    end
  end
end
