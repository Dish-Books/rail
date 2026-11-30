defmodule Rail.Issues.Actions.UploadAssetTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Issues.Clients.Gcs
  alias Rail.Issues.Schemas.Issue

  setup :stub_gcs_token

  test "upload_asset/4 puts an issue's file in GCS under its id and returns its address on Rail", %{
    project: project
  } do
    issue = %Issue{id: "iss_upload_local", project: project}

    Req.Test.expect(Gcs, fn conn ->
      assert %Plug.Conn{
               method: "PUT",
               host: "storage.googleapis.com",
               request_path: "/gcs_bucket/iss_upload_local/" <> name
             } = conn

      assert name =~ ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}-RAIL-1-demo\.webm\z/
      assert ["video/webm"] = Plug.Conn.get_req_header(conn, "content-type")
      assert ["Bearer gcs-token"] = Plug.Conn.get_req_header(conn, "authorization")
      assert {:ok, "WEBM_BYTES", conn} = Plug.Conn.read_body(conn)

      send(self(), {:put, name})
      Plug.Conn.send_resp(conn, 200, "")
    end)

    result = Issues.upload_asset(issue, "RAIL-1-demo.webm", "video/webm", "WEBM_BYTES")
    assert_received {:put, name}
    url = RailWeb.Endpoint.url() <> "/issues/iss_upload_local/assets/" <> name
    assert {:ok, ^url} = result
  end

  test "upload_asset/4 gives no address when GCS refuses the file", %{project: project} do
    issue = %Issue{id: "iss_upload_refused", project: project}

    Req.Test.expect(Gcs, fn conn -> Plug.Conn.send_resp(conn, 403, "AccessDenied") end)

    assert {:error, {:gcs_error, 403, "AccessDenied"}} =
             Issues.upload_asset(issue, "RAIL-1-chips.png", "image/png", "PNG_BYTES")

    Req.Test.expect(Gcs, &Req.Test.transport_error(&1, :econnrefused))

    assert {:error, %Req.TransportError{reason: :econnrefused}} =
             Issues.upload_asset(issue, "RAIL-1-chips.png", "image/png", "PNG_BYTES")
  end
end
