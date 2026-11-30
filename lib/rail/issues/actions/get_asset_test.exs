defmodule Rail.Issues.Actions.GetAssetTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Issues.Clients.Gcs
  alias Rail.Issues.Clients.R2
  alias Rail.Issues.Schemas.Issue

  setup :stub_gcs_token

  test "get_asset/2 reads an issue's file from GCS under that issue's id", %{project: project} do
    issue = %Issue{id: "iss_get_local", project: project}
    name = "#{Ecto.UUID.generate()}-RAIL-1-chips.png"

    Req.Test.expect(Gcs, fn conn ->
      assert %Plug.Conn{method: "GET", request_path: "/gcs_bucket/iss_get_local/" <> ^name} = conn
      assert ["Bearer gcs-token"] = Plug.Conn.get_req_header(conn, "authorization")

      conn
      |> Plug.Conn.put_resp_content_type("image/png", nil)
      |> Plug.Conn.send_resp(200, "PNG_BYTES")
    end)

    assert {:ok, "image/png", "PNG_BYTES"} = Issues.get_asset(issue, name)
  end

  test "get_asset/2 asks GCS for no name but one an upload writes", %{project: project} do
    issue = %Issue{id: "iss_get_refused", project: project}
    uuid = Ecto.UUID.generate()

    for name <- [
          "",
          "..",
          "../iss_other/#{uuid}-shot.png",
          "#{uuid}-shot.png/../../iss_other/#{uuid}-shot.png",
          "iss_other/#{uuid}-shot.png",
          "#{uuid}-shot.png?list-type=2",
          "#{uuid}-",
          "shot.png",
          "#{String.upcase(uuid)}-shot.png"
        ] do
      assert {:error, :not_found} = Issues.get_asset(issue, name)
    end
  end

  test "get_asset/2 says when GCS has no such file, or fails to answer", %{project: project} do
    issue = %Issue{id: "iss_get_missing", project: project}
    name = "#{Ecto.UUID.generate()}-RAIL-1-demo.webm"

    Req.Test.expect(Gcs, &Plug.Conn.send_resp(&1, 404, "NoSuchKey"))
    assert {:error, :not_found} = Issues.get_asset(issue, name)

    Req.Test.expect(Gcs, &Plug.Conn.send_resp(&1, 500, "InternalError"))
    assert {:error, {:gcs_error, 500, "InternalError"}} = Issues.get_asset(issue, name)

    Req.Test.expect(Gcs, fn conn ->
      conn
      |> Plug.Conn.delete_resp_header("content-type")
      |> Plug.Conn.send_resp(200, "BYTES")
    end)

    assert {:ok, "application/octet-stream", "BYTES"} = Issues.get_asset(issue, name)

    Req.Test.expect(Gcs, &Req.Test.transport_error(&1, :timeout))
    assert {:error, %Req.TransportError{reason: :timeout}} = Issues.get_asset(issue, name)
  end

  test "get_asset/2 reads a file not yet moved from R2, while R2 is configured, and copies it to GCS", %{
    project: project
  } do
    stub(R2, :configured?, fn -> true end)
    issue = %Issue{id: "iss_get_moved", project: project}
    name = "#{Ecto.UUID.generate()}-RAIL-1-chips.png"
    key = "iss_get_moved/#{name}"

    Req.Test.expect(Gcs, 2, fn conn ->
      case conn.method do
        "GET" ->
          Plug.Conn.send_resp(conn, 404, "")

        "PUT" ->
          assert conn.request_path == "/gcs_bucket/" <> key
          assert {:ok, "PNG_BYTES", conn} = Plug.Conn.read_body(conn)
          assert ["image/png"] = Plug.Conn.get_req_header(conn, "content-type")
          Plug.Conn.send_resp(conn, 200, "")
      end
    end)

    Req.Test.expect(R2, fn conn ->
      assert conn.request_path == "/" <> key

      conn
      |> Plug.Conn.put_resp_content_type("image/png", nil)
      |> Plug.Conn.send_resp(200, "PNG_BYTES")
    end)

    assert {:ok, "image/png", "PNG_BYTES"} = Issues.get_asset(issue, name)

    # One GCS has is never asked of R2, and one neither has is not found.
    Req.Test.expect(Gcs, &Plug.Conn.send_resp(&1, 200, "ON_GCS"))
    assert {:ok, _type, "ON_GCS"} = Issues.get_asset(issue, name)

    Req.Test.expect(Gcs, &Plug.Conn.send_resp(&1, 404, ""))
    Req.Test.expect(R2, &Plug.Conn.send_resp(&1, 404, "NoSuchKey"))
    assert {:error, :not_found} = Issues.get_asset(issue, name)

    # R2 failing is said as R2's, and a file it serves with no type is plain bytes.
    for {answer, expected} <- [
          {&Plug.Conn.send_resp(&1, 500, "InternalError"), {:error, {:r2_error, 500, "InternalError"}}},
          {&Req.Test.transport_error(&1, :timeout), {:error, %Req.TransportError{reason: :timeout}}}
        ] do
      Req.Test.expect(Gcs, &Plug.Conn.send_resp(&1, 404, ""))
      Req.Test.expect(R2, answer)
      assert ^expected = Issues.get_asset(issue, name)
    end

    Req.Test.expect(Gcs, 2, &Plug.Conn.send_resp(&1, if(&1.method == "GET", do: 404, else: 200), ""))
    Req.Test.expect(R2, &(&1 |> Plug.Conn.delete_resp_header("content-type") |> Plug.Conn.send_resp(200, "BYTES")))
    assert {:ok, "application/octet-stream", "BYTES"} = Issues.get_asset(issue, name)
  end

  test "get_asset/2 asks nothing of GCS without a token", %{project: project} do
    stub(Goth, :fetch, fn Rail.Goth -> {:error, %RuntimeError{message: "no credentials"}} end)
    issue = %Issue{id: "iss_get_tokenless", project: project}

    assert {:error, %RuntimeError{}} = Issues.get_asset(issue, "#{Ecto.UUID.generate()}-RAIL-1-chips.png")
  end
end
