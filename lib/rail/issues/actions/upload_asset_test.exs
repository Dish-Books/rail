defmodule Rail.Issues.Actions.UploadAssetTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Storage.Clients.ObjectStorage

  test "upload_asset/4 puts an issue's file in the bucket under its id and returns its address on Rail", %{
    project: project
  } do
    issue = %Issue{id: "iss_upload_local", project: project}

    Req.Test.expect(ObjectStorage, fn conn ->
      assert %Plug.Conn{
               method: "PUT",
               host: "storage.test",
               request_path: "/rail_bucket/iss_upload_local/" <> name
             } = conn

      assert name =~ ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}-RAIL-1-demo\.webm\z/
      assert ["video/webm"] = Plug.Conn.get_req_header(conn, "content-type")

      assert ["AWS4-HMAC-SHA256 Credential=storage_access_key_id/" <> scope] =
               Plug.Conn.get_req_header(conn, "authorization")

      assert scope =~ ~r"\A\d{8}/auto/s3/aws4_request,"
      assert {:ok, "WEBM_BYTES", conn} = Plug.Conn.read_body(conn)

      send(self(), {:put, name})
      Plug.Conn.send_resp(conn, 200, "")
    end)

    result = Issues.upload_asset(issue, "RAIL-1-demo.webm", "video/webm", "WEBM_BYTES")
    assert_received {:put, name}
    url = RailWeb.Endpoint.url() <> "/issues/iss_upload_local/assets/" <> name
    assert {:ok, ^url} = result
  end

  test "upload_asset/4 gives no address when the bucket refuses the file", %{project: project} do
    issue = %Issue{id: "iss_upload_refused", project: project}

    Req.Test.expect(ObjectStorage, fn conn -> Plug.Conn.send_resp(conn, 403, "AccessDenied") end)

    assert {:error, {:storage_error, 403, "AccessDenied"}} =
             Issues.upload_asset(issue, "RAIL-1-chips.png", "image/png", "PNG_BYTES")

    Req.Test.expect(ObjectStorage, &Req.Test.transport_error(&1, :econnrefused))

    assert {:error, %Req.TransportError{reason: :econnrefused}} =
             Issues.upload_asset(issue, "RAIL-1-chips.png", "image/png", "PNG_BYTES")
  end
end
