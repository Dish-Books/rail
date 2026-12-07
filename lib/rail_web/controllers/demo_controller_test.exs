defmodule RailWeb.DemoControllerTest do
  use RailWeb.ConnCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Repo
  alias Rail.Storage.Clients.ObjectStorage
  alias Rail.Users

  setup %{conn: conn, project: project} do
    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "gh_demo_controller",
        login: "demo_controller_user",
        email: "demo_controller_user@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})

    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Demo Controller"})

    {:ok, task} = Pipeline.create_task(issue, :review)
    video = "tasks/#{task.id}/demo/web/demo.webm"
    Repo.insert!(%Demo{task_id: task.id, video: video})

    Req.Test.stub(ObjectStorage, fn %{method: "GET"} = conn ->
      assert conn.request_path == "/rail_bucket/" <> video
      conn |> Plug.Conn.put_resp_content_type("video/webm") |> Plug.Conn.send_resp(200, "0123456789")
    end)

    %{conn: log_in_user(conn, user), task: task}
  end

  test "serves the recording Review made, out of the bucket", %{conn: conn, task: task} do
    conn = get(conn, ~p"/tasks/#{task.id}/demo/video")

    assert response(conn, 200) == "0123456789"
    assert response_content_type(conn, :webm) =~ "video/webm"
    assert get_resp_header(conn, "accept-ranges") == ["bytes"]
  end

  test "answers the range a player asks for", %{conn: conn, task: task} do
    conn = conn |> put_req_header("range", "bytes=2-5") |> get(~p"/tasks/#{task.id}/demo/video")

    assert response(conn, 206) == "2345"
    assert get_resp_header(conn, "content-range") == ["bytes 2-5/10"]
  end

  test "a range with no end runs to the end of the file", %{conn: conn, task: task} do
    conn = conn |> put_req_header("range", "bytes=7-") |> get(~p"/tasks/#{task.id}/demo/video")

    assert response(conn, 206) == "789"
    assert get_resp_header(conn, "content-range") == ["bytes 7-9/10"]
  end

  test "a range past the end of the file is answered with the whole of it", %{conn: conn, task: task} do
    conn = conn |> put_req_header("range", "bytes=40-50") |> get(~p"/tasks/#{task.id}/demo/video")

    assert response(conn, 200) == "0123456789"
  end

  test "a range Rail does not understand is answered with the whole file", %{conn: conn, task: task} do
    for range <- ["bytes=nonsense", "bytes=5-2", "bytes=1-2-3", "seconds=0-4"] do
      conn = conn |> put_req_header("range", range) |> get(~p"/tasks/#{task.id}/demo/video")

      assert response(conn, 200) == "0123456789"
    end
  end

  test "a task with no recording, or one the bucket no longer has, has nothing to serve", %{conn: conn, task: task} do
    Repo.update_all(Demo, set: [video: nil])
    assert conn |> get(~p"/tasks/#{task.id}/demo/video") |> response(404)

    Repo.update_all(Demo, set: [video: "gone/demo.webm"])
    Req.Test.stub(ObjectStorage, &Plug.Conn.send_resp(&1, 404, ""))
    assert conn |> get(~p"/tasks/#{task.id}/demo/video") |> response(404)
  end

  test "a task that is not a task has nothing to serve", %{conn: conn} do
    assert conn |> get(~p"/tasks/tsk_missing/demo/video") |> response(404)
  end

  test "the recording of a task in a project the user cannot access is not found", %{conn: conn, task: task} do
    {:ok, outsider} =
      Users.register_oauth_user(%{
        github_id: "gh_outsider",
        login: "outsider-demo-controller",
        email: "outsider-demo-controller@example.com"
      })

    {:ok, outsider} = Users.update_user(system_scope(), outsider, %{project_ids: ["prj_other"]})
    conn = log_in_user(conn, outsider)

    assert conn |> get(~p"/tasks/#{task.id}/demo/video") |> response(404) == "Not found"
  end

  test "serves iOS's recording, and only for a platform Rail knows", %{conn: conn, task: task} do
    Repo.insert!(%Demo{task_id: task.id, platform: :ios, video: "ios/demo.webm"})

    Req.Test.stub(ObjectStorage, fn %{request_path: "/rail_bucket/" <> key} = conn ->
      Plug.Conn.send_resp(conn, 200, if(key == "ios/demo.webm", do: "ios video", else: "0123456789"))
    end)

    assert conn |> get(~p"/tasks/#{task.id}/demo/video?platform=ios") |> response(200) == "ios video"
    assert conn |> get(~p"/tasks/#{task.id}/demo/video?platform=android") |> response(404)
    assert conn |> get(~p"/tasks/#{task.id}/demo/video?platform=..") |> response(200) == "0123456789"
  end
end
