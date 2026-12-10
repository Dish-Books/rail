defmodule Rail.Slack.ClientTest do
  use Rail.DataCase, async: true

  alias Rail.Projects.Schemas.SlackWorkspace
  alias Rail.Slack

  setup do
    %{workspace: %SlackWorkspace{token: "xoxb-bot", app_token: "xapp-app"}}
  end

  test "bot calls go out on the bot token and hand back Slack's body", %{workspace: workspace} do
    Req.Test.expect(Slack, fn conn ->
      assert conn.request_path == "/api/auth.test"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer xoxb-bot"]
      Req.Test.json(conn, %{"ok" => true, "team_id" => "T1", "bot_id" => "B1", "user_id" => "U1"})
    end)

    assert {:ok, %{"team_id" => "T1", "bot_id" => "B1"}} = Slack.auth_test(workspace)
  end

  test "a body Slack marks not ok is an error", %{workspace: workspace} do
    Req.Test.expect(Slack, &Req.Test.json(&1, %{"ok" => false, "error" => "invalid_auth"}))

    assert {:error, {:slack_error, "invalid_auth"}} = Slack.auth_test(workspace)
  end

  test "a failed request is an error", %{workspace: workspace} do
    Req.Test.expect(Slack, &Plug.Conn.send_resp(&1, 500, "down"))

    assert {:error, {:slack_error, 500}} = Slack.auth_test(workspace)
  end

  test "a Slack that cannot be reached is an error", %{workspace: workspace} do
    Req.Test.expect(Slack, &Req.Test.transport_error(&1, :econnrefused))

    assert {:error, %Req.TransportError{reason: :econnrefused}} = Slack.auth_test(workspace)
  end

  test "lists public and private channels across pages", %{workspace: workspace} do
    Req.Test.expect(Slack, fn conn ->
      assert %{"types" => "public_channel,private_channel", "exclude_archived" => "true"} = conn.query_params
      refute conn.query_params["cursor"]

      Req.Test.json(conn, %{
        "ok" => true,
        "channels" => [%{"id" => "C1", "name" => "feedback"}],
        "response_metadata" => %{"next_cursor" => "page2"}
      })
    end)

    Req.Test.expect(Slack, fn conn ->
      assert %{"cursor" => "page2"} = conn.query_params

      Req.Test.json(conn, %{
        "ok" => true,
        "channels" => [%{"id" => "C2", "name" => "billing"}],
        "response_metadata" => %{"next_cursor" => ""}
      })
    end)

    assert {:ok, [%{"id" => "C1"}, %{"id" => "C2"}]} = Slack.list_channels(workspace)
  end

  test "reads a thread's replies, a user and a permalink", %{workspace: workspace} do
    Req.Test.expect(Slack, fn conn ->
      assert conn.request_path == "/api/conversations.replies"
      assert %{"channel" => "C1", "ts" => "1.0"} = conn.query_params
      Req.Test.json(conn, %{"ok" => true, "messages" => [%{"ts" => "1.0"}, %{"ts" => "2.0"}]})
    end)

    Req.Test.expect(Slack, fn conn ->
      assert %{"user" => "U9"} = conn.query_params
      Req.Test.json(conn, %{"ok" => true, "user" => %{"id" => "U9", "real_name" => "Priya"}})
    end)

    Req.Test.expect(Slack, fn conn ->
      assert %{"channel" => "C1", "message_ts" => "1.0"} = conn.query_params
      Req.Test.json(conn, %{"ok" => true, "permalink" => "https://slack.example/p1"})
    end)

    assert {:ok, [%{"ts" => "1.0"}, %{"ts" => "2.0"}]} = Slack.replies(workspace, "C1", "1.0")
    assert {:ok, %{"id" => "U9", "real_name" => "Priya"}} = Slack.user_info(workspace, "U9")
    assert {:ok, "https://slack.example/p1"} = Slack.permalink(workspace, "C1", "1.0")
  end

  test "reads what was posted in a channel after a ts", %{workspace: workspace} do
    Req.Test.expect(Slack, fn conn ->
      assert conn.request_path == "/api/conversations.history"
      assert %{"channel" => "C1", "oldest" => "1.0"} = conn.query_params
      Req.Test.json(conn, %{"ok" => true, "messages" => [%{"ts" => "3.0"}, %{"ts" => "2.0"}]})
    end)

    assert {:ok, [%{"ts" => "3.0"}, %{"ts" => "2.0"}]} = Slack.history(workspace, "C1", "1.0")
  end

  test "describes one channel on the bot token, and a channel it cannot see is an error", %{workspace: workspace} do
    Req.Test.expect(Slack, fn conn ->
      assert conn.request_path == "/api/conversations.info"
      assert %{"channel" => "C1"} = conn.query_params
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer xoxb-bot"]
      Req.Test.json(conn, %{"ok" => true, "channel" => %{"id" => "C1", "name" => "rail-learnings"}})
    end)

    assert {:ok, %{"id" => "C1", "name" => "rail-learnings"}} = Slack.channel_info(workspace, "C1")

    Req.Test.expect(Slack, &Req.Test.json(&1, %{"ok" => false, "error" => "channel_not_found"}))

    assert {:error, {:slack_error, "channel_not_found"}} = Slack.channel_info(workspace, "C_GONE")
  end

  test "opens a Socket Mode connection on the app-level token", %{workspace: workspace} do
    Req.Test.expect(Slack, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/api/apps.connections.open"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer xapp-app"]
      Req.Test.json(conn, %{"ok" => true, "url" => "wss://wss.slack.example/link"})
    end)

    assert {:ok, "wss://wss.slack.example/link"} = Slack.open_connection(workspace)
  end

  test "posts a new message in a channel as the bot, outside any thread, and hands back its ts", %{workspace: workspace} do
    Req.Test.expect(Slack, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert conn.request_path == "/api/chat.postMessage"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer xoxb-bot"]
      assert Jason.decode!(body) == %{"channel" => "C1", "text" => "Learnings for rail"}
      Req.Test.json(conn, %{"ok" => true, "ts" => "1790000000.000200"})
    end)

    assert {:ok, "1790000000.000200"} = Slack.post_channel_message(workspace, "C1", "Learnings for rail")

    Req.Test.expect(Slack, &Req.Test.json(&1, %{"ok" => false, "error" => "missing_scope"}))
    assert {:error, {:slack_error, "missing_scope"}} = Slack.post_channel_message(workspace, "C1", "x")
  end

  test "posts in a thread on the token it is given" do
    Req.Test.expect(Slack, fn conn ->
      assert conn.request_path == "/api/chat.postMessage"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer xoxp-person"]

      assert %{"channel" => "C1", "thread_ts" => "1.0", "text" => "Thanks"} =
               conn |> Req.Test.raw_body() |> Jason.decode!()

      Req.Test.json(conn, %{"ok" => true, "ts" => "3.0"})
    end)

    assert {:ok, %{"ts" => "3.0"}} = Slack.post_message("xoxp-person", "C1", "1.0", "Thanks")
  end

  describe "downloading a file" do
    setup do
      %{url: "https://files.slack.com/files-pri/T1-F1/shot.png"}
    end

    test "sends the bot token and hands back the image's bytes", %{workspace: workspace, url: url} do
      Req.Test.expect(Slack, fn conn ->
        assert conn.request_path == "/files-pri/T1-F1/shot.png"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer xoxb-bot"]
        conn |> Plug.Conn.put_resp_content_type("image/png", nil) |> Plug.Conn.send_resp(200, "png-bytes")
      end)

      assert {:ok, "png-bytes"} = Slack.download_file(workspace, url)
    end

    test "hands back a video's bytes too", %{workspace: workspace, url: url} do
      Req.Test.expect(Slack, fn conn ->
        conn |> Plug.Conn.put_resp_content_type("video/quicktime", nil) |> Plug.Conn.send_resp(200, "mov-bytes")
      end)

      assert {:ok, "mov-bytes"} = Slack.download_file(workspace, url)
    end

    test "hands back a spreadsheet's bytes, as an .xlsx, a CSV or a TSV", %{workspace: workspace, url: url} do
      for content_type <- [
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            "text/csv; charset=utf-8",
            "text/tab-separated-values"
          ] do
        Req.Test.expect(Slack, fn conn ->
          conn |> Plug.Conn.put_resp_content_type(content_type, nil) |> Plug.Conn.send_resp(200, "sheet-bytes")
        end)

        assert {:ok, "sheet-bytes"} = Slack.download_file(workspace, url)
      end
    end

    test "a page that is neither an image nor a video is an error, as Slack answers an app without files:read", %{
      workspace: workspace,
      url: url
    } do
      Req.Test.expect(Slack, &Req.Test.html(&1, "<html>Sign in to Slack</html>"))

      assert {:error, {:slack_error, :not_media}} = Slack.download_file(workspace, url)
    end

    test "a file Slack will not serve is an error", %{workspace: workspace, url: url} do
      Req.Test.expect(Slack, &Plug.Conn.send_resp(&1, 404, "gone"))

      assert {:error, {:slack_error, 404}} = Slack.download_file(workspace, url)
    end

    test "never sends the token anywhere but Slack's file host", %{workspace: workspace} do
      test = self()

      Req.Test.stub(Slack, fn conn ->
        send(test, :requested)
        Plug.Conn.send_resp(conn, 200, "leaked")
      end)

      for url <- [
            "https://evil.example/files-pri/T1-F1/shot.png",
            "http://files.slack.com/files-pri/T1-F1/shot.png",
            "https://files.slack.com.evil.example/shot.png"
          ] do
        assert {:error, :not_a_slack_file} = Slack.download_file(workspace, url)
      end

      refute_received :requested
    end
  end

  test "asks a person to let Rail post as them" do
    url = Slack.authorize_url(state: "st", team: "T1")

    assert %URI{host: "slack.com", path: "/oauth/v2/authorize", query: query} = URI.parse(url)

    assert %{"user_scope" => "chat:write", "state" => "st", "team" => "T1", "client_id" => "slack_client_id"} =
             URI.decode_query(query)
  end

  test "trades an authorization code for the person's token" do
    Req.Test.expect(Slack, fn conn ->
      assert conn.request_path == "/api/oauth.v2.access"
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert %{"code" => "c0de", "client_secret" => "slack_client_secret"} = URI.decode_query(body)
      Req.Test.json(conn, %{"ok" => true, "authed_user" => %{"id" => "U1", "access_token" => "xoxp-1"}})
    end)

    assert {:ok, %{"authed_user" => %{"access_token" => "xoxp-1"}}} = Slack.exchange_code("c0de")
  end
end
