defmodule Rail.Issues.Clients.ObjectStorageTest do
  # Not async: the keyless cases change the app's storage config, which every other test's uploads read.
  use Rail.DataCase, async: false

  alias Rail.Issues.Clients.ObjectStorage

  test "with an access key it signs with SigV4, at the bucket's own path" do
    Req.Test.expect(ObjectStorage, fn conn ->
      assert conn.method == "PUT"
      assert conn.request_path == "/rail_bucket/issue_id/uuid-shot.png"

      assert ["AWS4-HMAC-SHA256 Credential=storage_access_key_id/" <> _rest] =
               Plug.Conn.get_req_header(conn, "authorization")

      Plug.Conn.send_resp(conn, 200, "")
    end)

    assert :ok = ObjectStorage.put_object("issue_id/uuid-shot.png", "image/png", "png bytes")
  end

  describe "with no access key" do
    setup do
      config = Application.get_env(:rail, :object_storage)
      Application.put_env(:rail, :object_storage, Keyword.merge(config, access_key_id: nil, secret_access_key: nil))
      on_exit(fn -> Application.put_env(:rail, :object_storage, config) end)
    end

    test "it sends Goth's token instead" do
      stub(Goth, :fetch, fn Rail.Goth -> {:ok, %Goth.Token{token: "test_token"}} end)

      Req.Test.expect(ObjectStorage, fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test_token"]
        conn |> Plug.Conn.put_resp_content_type("image/png", nil) |> Plug.Conn.send_resp(200, "png bytes")
      end)

      assert {:ok, "image/png", "png bytes"} = ObjectStorage.get_object("issue_id/uuid-shot.png")
    end

    test "an empty key counts as none" do
      config = Application.get_env(:rail, :object_storage)
      Application.put_env(:rail, :object_storage, Keyword.put(config, :access_key_id, ""))
      stub(Goth, :fetch, fn Rail.Goth -> {:ok, %Goth.Token{token: "test_token"}} end)

      Req.Test.expect(ObjectStorage, fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test_token"]
        Plug.Conn.send_resp(conn, 200, "")
      end)

      assert :ok = ObjectStorage.put_object("issue_id/uuid-shot.png", "image/png", "png bytes")
    end

    test "with Goth failing or gone it returns an error and sends nothing" do
      stub(Goth, :fetch, fn Rail.Goth -> {:error, :refused} end)
      assert {:error, {:goth_unavailable, :refused}} = ObjectStorage.get_object("issue_id/uuid-shot.png")

      stub(Goth, :fetch, fn Rail.Goth -> exit(:timeout) end)

      assert {:error, {:goth_unavailable, :timeout}} =
               ObjectStorage.put_object("issue_id/uuid-shot.png", "image/png", "png bytes")
    end
  end
end
