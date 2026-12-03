defmodule RailWeb.ScreenControllerTest do
  use RailWeb.ConnCase, async: true

  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Storage.Clients.ObjectStorage
  alias Rail.Users

  setup %{conn: conn, project: project} do
    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "gh_screen_controller",
        login: "screen_controller_user",
        email: "screen_controller_user@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})
    task = learnings_task(project, "SCT-1", :review)

    Repo.insert!(%Screen{
      task_id: task.id,
      key: "toolbar",
      label: "Toolbar",
      file: "screens/toolbar/1.jpg",
      taken_at: DateTime.utc_now()
    })

    Req.Test.stub(ObjectStorage, fn %{method: "GET", request_path: "/rail_bucket/tasks/" <> key} = conn ->
      Plug.Conn.send_resp(
        conn,
        200,
        if(String.ends_with?(key, "/qa/screens/toolbar/1.jpg"), do: "jpeg bytes", else: "ios jpeg")
      )
    end)

    %{conn: log_in_user(conn, user), task: task, user: user}
  end

  test "serves a state's picture by its key out of the bucket, never sniffed or cached", %{conn: conn, task: task} do
    conn = get(conn, ~p"/tasks/#{task.id}/screens/toolbar")

    assert response(conn, 200) == "jpeg bytes"
    assert ["image/jpeg"] = get_resp_header(conn, "content-type")
    assert ["nosniff"] = get_resp_header(conn, "x-content-type-options")
    assert ["private, no-cache"] = get_resp_header(conn, "cache-control")
  end

  test "serves nothing the listing does not name, nor a picture the bucket no longer has", %{conn: conn, task: task} do
    assert conn |> get(~p"/tasks/#{task.id}/screens/other") |> response(404)
    assert conn |> get(~p"/tasks/#{task.id}/screens/..%2F..%2Fetc") |> response(404)
    assert conn |> get(~p"/tasks/tsk_missing/screens/toolbar") |> response(404)

    Req.Test.stub(ObjectStorage, &Plug.Conn.send_resp(&1, 404, ""))
    assert conn |> get(~p"/tasks/#{task.id}/screens/toolbar") |> response(404)
  end

  test "serves nothing from a project the reader cannot open", %{conn: conn, task: task} do
    other =
      Repo.insert!(%Project{
        name: "Other",
        github_repo: "org/other-screens",
        github_installation_id: 2,
        default_branch: "main",
        key: "OTHSC"
      })

    {:ok, _moved} = task |> Ecto.Changeset.change(project_id: other.id) |> Repo.update()

    assert conn |> get(~p"/tasks/#{task.id}/screens/toolbar") |> response(404)
  end

  test "serves an iOS state's picture by its key", %{conn: conn, task: task} do
    Repo.insert!(%Screen{
      task_id: task.id,
      platform: :ios,
      key: "ios-toolbar",
      label: "Toolbar",
      file: "ios/screens/ios-toolbar/1.jpg",
      taken_at: DateTime.utc_now()
    })

    assert conn |> get(~p"/tasks/#{task.id}/screens/ios-toolbar") |> response(200) == "ios jpeg"
    assert conn |> get(~p"/tasks/#{task.id}/screens/android-toolbar") |> response(404)
  end
end
