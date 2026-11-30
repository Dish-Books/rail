defmodule Rail.Issues.Workers.MoveAssetsToGcsTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Issues.Clients.Gcs
  alias Rail.Issues.Clients.R2
  alias Rail.Issues.Workers.MoveAssetsToGcs

  setup :stub_gcs_token

  test "does nothing once R2 is no longer configured" do
    assert :ok = perform_job(MoveAssetsToGcs, %{})
  end

  test "copies every file R2 has and GCS lacks, page by page" do
    stub(R2, :configured?, fn -> true end)

    Req.Test.stub(R2, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      case {conn.request_path, conn.query_params} do
        {"/", %{"list-type" => "2", "continuation-token" => "page&2"}} ->
          Plug.Conn.send_resp(conn, 200, "<ListBucketResult><Key>iss_b/2-b&amp;c.png</Key></ListBucketResult>")

        {"/", %{"list-type" => "2"}} ->
          Plug.Conn.send_resp(
            conn,
            200,
            "<ListBucketResult><Key>iss_a/1-a.png</Key><Key>iss_a/1-kept.png</Key>" <>
              "<NextContinuationToken>page&amp;2</NextContinuationToken></ListBucketResult>"
          )

        {"/" <> _key, _params} ->
          conn |> Plug.Conn.put_resp_content_type("image/png", nil) |> Plug.Conn.send_resp(200, "BYTES")
      end
    end)

    test_pid = self()

    Req.Test.stub(Gcs, fn conn ->
      case {conn.method, conn.request_path} do
        {"HEAD", "/gcs_bucket/iss_a/1-kept.png"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"HEAD", _missing} ->
          Plug.Conn.send_resp(conn, 404, "")

        {"PUT", "/gcs_bucket/" <> key} ->
          send(test_pid, {:put, key})
          Plug.Conn.send_resp(conn, 200, "")
      end
    end)

    assert :ok = perform_job(MoveAssetsToGcs, %{})
    assert_received {:put, "iss_a/1-a.png"}
    assert_received {:put, "iss_b/2-b&c.png"}
    refute_received {:put, _kept}
  end

  test "stops at the first file it cannot move, to try again on its next run" do
    stub(R2, :configured?, fn -> true end)
    Req.Test.stub(R2, &Plug.Conn.send_resp(&1, 200, "<ListBucketResult><Key>iss_a/1-a.png</Key></ListBucketResult>"))

    for answer <- [&Plug.Conn.send_resp(&1, 403, "denied"), &Req.Test.transport_error(&1, :econnrefused)] do
      Req.Test.expect(Gcs, answer)
      assert {:error, {"iss_a/1-a.png", _reason}} = perform_job(MoveAssetsToGcs, %{})
    end

    Req.Test.stub(R2, &Plug.Conn.send_resp(&1, 500, "down"))
    assert {:error, {:r2_error, 500, "down"}} = perform_job(MoveAssetsToGcs, %{})

    Req.Test.stub(R2, &Req.Test.transport_error(&1, :timeout))
    assert {:error, %Req.TransportError{}} = perform_job(MoveAssetsToGcs, %{})
  end
end
