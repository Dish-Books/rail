defmodule RailWeb.TriageImageControllerTest do
  use RailWeb.ConnCase, async: true

  alias Rail.Triage
  alias Rail.Triage.Schemas.Message
  alias Rail.Triage.Schemas.Thread
  alias Rail.Users

  setup %{conn: conn} do
    %{project: project} = triage_project()
    %{workspace: workspace, channel: channel} = connect_slack_channel(project)

    stub_slack(
      files: %{
        "/files-pri/T1-F_SHOT/button.png" => {"image/png", "png-bytes"},
        "/files-pri/T1-F_CLIP/approve.mov" => {"video/quicktime", "0123456789"}
      }
    )

    {:ok, %Thread{id: thread_id}} =
      Triage.handle_slack_event(
        workspace,
        slack_message_event(channel, %{
          "subtype" => "file_share",
          "files" => [
            %{
              "id" => "F_SHOT",
              "name" => "button.png",
              "mimetype" => "image/png",
              "url_private" => "https://files.slack.com/files-pri/T1-F_SHOT/button.png"
            },
            %{
              "id" => "F_GONE",
              "name" => "gone.png",
              "mimetype" => "image/png",
              "url_private" => "https://files.slack.com/files-pri/T1-F_GONE/gone.png"
            },
            %{"id" => "F_HIDDEN", "file_access" => "check_file_info"},
            %{
              "id" => "F_CLIP",
              "name" => "approve.mov",
              "mimetype" => "video/quicktime",
              "url_private" => "https://files.slack.com/files-pri/T1-F_CLIP/approve.mov"
            }
          ]
        })
      )

    {:ok, %Thread{messages: [%Message{id: message_id}]}} = Triage.get_triage_thread(system_scope(), thread_id)

    {:ok, user} =
      Users.register_oauth_user(%{github_id: "gh_triage_image", login: "triage_image", email: "ti@example.com"})

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})

    %{conn: log_in_user(conn, user), user: user, message_id: message_id}
  end

  test "a tester is sent to Testing rather than served", %{conn: conn, user: user, message_id: message_id} do
    {:ok, user} = Users.update_user(system_scope(), user, %{roles: [:tester]})

    conn = get(log_in_user(conn, user), ~p"/triage/messages/#{message_id}/images/F_SHOT")

    assert redirected_to(conn) == ~p"/testing"
  end

  test "a teammate with the project gets the image, typed as stored and never run as a page", %{
    conn: conn,
    message_id: message_id
  } do
    conn = get(conn, ~p"/triage/messages/#{message_id}/images/F_SHOT")

    assert response(conn, 200) == "png-bytes"
    assert get_resp_header(conn, "content-type") == ["image/png"]
    assert get_resp_header(conn, "cache-control") == ["private, max-age=3600"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "content-security-policy") == ["sandbox"]
  end

  test "a stranger is sent to sign in rather than served", %{message_id: message_id} do
    conn = get(build_conn(), ~p"/triage/messages/#{message_id}/images/F_SHOT")

    assert redirected_to(conn) =~ "/sign-in"
  end

  test "a teammate without the project gets nothing, while an admin is served", %{
    conn: conn,
    message_id: message_id
  } do
    {:ok, outsider} =
      Users.register_oauth_user(%{
        github_id: "gh_outsider",
        login: "outsider-triage-image-controller",
        email: "outsider-triage-image-controller@example.com"
      })

    {:ok, outsider} = Users.update_user(system_scope(), outsider, %{project_ids: ["prj_other"]})

    assert conn |> log_in_user(outsider) |> get(~p"/triage/messages/#{message_id}/images/F_SHOT") |> response(404) ==
             "Not found"

    {:ok, admin} =
      Users.register_oauth_user(%{
        github_id: "gh_image_admin",
        login: "image_admin",
        email: "a-triage-image-controller@x.com",
        admin: true
      })

    assert conn |> log_in_user(admin) |> get(~p"/triage/messages/#{message_id}/images/F_SHOT") |> response(200) ==
             "png-bytes"
  end

  test "an image Slack will not serve and a file Slack withheld are not found", %{conn: conn, message_id: message_id} do
    assert conn |> get(~p"/triage/messages/#{message_id}/images/F_GONE") |> response(404) == "Not found"
    assert conn |> get(~p"/triage/messages/#{message_id}/images/F_HIDDEN") |> response(404) == "Not found"
  end

  test "a video is served whole, or by the byte range a player asks for", %{conn: conn, message_id: message_id} do
    path = ~p"/triage/messages/#{message_id}/images/F_CLIP"

    whole = get(conn, path)
    assert response(whole, 200) == "0123456789"
    assert get_resp_header(whole, "content-type") == ["video/quicktime"]
    assert get_resp_header(whole, "accept-ranges") == ["bytes"]

    for {asked, part, served} <- [
          {"bytes=0-1", "01", "bytes 0-1/10"},
          {"bytes=4-", "456789", "bytes 4-9/10"},
          {"bytes=7-99", "789", "bytes 7-9/10"},
          {"bytes=-3", "789", "bytes 7-9/10"}
        ] do
      ranged = conn |> put_req_header("range", asked) |> get(path)
      assert response(ranged, 206) == part
      assert get_resp_header(ranged, "content-range") == [served]
    end

    for asked <- ["bytes=10-", "bytes=5-2", "bytes=-0", "bytes=-"] do
      refused = conn |> put_req_header("range", asked) |> get(path)
      assert response(refused, 416) == ""
      assert get_resp_header(refused, "content-range") == ["bytes */10"]
    end

    assert conn |> put_req_header("range", "bytes=0-1,4-5") |> get(path) |> response(200) == "0123456789"
  end
end
