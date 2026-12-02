defmodule RailWeb.AttachmentControllerTest do
  use RailWeb.ConnCase, async: true

  alias Rail.Pipeline.Schemas.TaskAttachment
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Users

  setup %{conn: conn, project: project} do
    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "gh_attachment_controller",
        login: "attachment_controller_user",
        email: "attachment_controller_user@example.com"
      })

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})
    task = learnings_task(project, "ATC-1")
    name = "#{Ecto.UUID.generate()}.png"
    bucket = stub_bucket()
    put_bucket_object(bucket, "tasks/#{task.id}/attachments/#{name}", "image/png", "png bytes")
    Repo.insert!(%TaskAttachment{task_id: task.id, project_id: task.project_id, name: name})

    %{conn: log_in_user(conn, user), task: task, name: name, bucket: bucket}
  end

  test "serves a sent picture typed by its extension, never sniffed and never run", %{
    conn: conn,
    task: task,
    name: name
  } do
    conn = get(conn, ~p"/tasks/#{task.id}/attachments/#{name}")

    assert response(conn, 200) == "png bytes"
    assert ["image/png"] = get_resp_header(conn, "content-type")
    assert ["nosniff"] = get_resp_header(conn, "x-content-type-options")
    assert ["sandbox"] = get_resp_header(conn, "content-security-policy")
    assert ["private, max-age=86400"] = get_resp_header(conn, "cache-control")
  end

  test "serves nothing a send did not keep, nor a picture the bucket lost", %{
    conn: conn,
    task: task,
    name: name,
    bucket: bucket
  } do
    lost = "#{Ecto.UUID.generate()}.jpg"
    unkept = "#{Ecto.UUID.generate()}.png"
    put_bucket_object(bucket, "tasks/#{task.id}/attachments/#{unkept}", "image/png", "unkept")
    Repo.insert!(%TaskAttachment{task_id: task.id, project_id: task.project_id, name: lost})

    assert conn |> get(~p"/tasks/#{task.id}/attachments/#{unkept}") |> response(404)
    assert conn |> get(~p"/tasks/#{task.id}/attachments/#{lost}") |> response(404)
    assert conn |> get(~p"/tasks/#{task.id}/attachments/..%2F..%2Fetc") |> response(404)
    assert conn |> get(~p"/tasks/#{task.id}/attachments/notes.txt") |> response(404)
    assert conn |> get(~p"/tasks/tsk_missing/attachments/#{name}") |> response(404)
  end

  test "serves nothing from a project the reader cannot open", %{conn: conn, task: task, name: name} do
    other =
      Repo.insert!(%Project{
        name: "Other",
        github_repo: "org/other-attachments",
        github_installation_id: 2,
        default_branch: "main",
        key: "OTHAT"
      })

    {:ok, _moved} = task |> Ecto.Changeset.change(project_id: other.id) |> Repo.update()

    assert conn |> get(~p"/tasks/#{task.id}/attachments/#{name}") |> response(404)
  end
end
