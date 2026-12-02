defmodule Rail.Pipeline.Workers.DeleteObjectsTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Pipeline.Workers.DeleteObjects
  alias Rail.Storage.Clients.ObjectStorage

  test "deletes every object under each prefix" do
    Req.Test.stub(ObjectStorage, fn
      %{method: "GET"} = conn ->
        %{"prefix" => prefix} = Plug.Conn.fetch_query_params(conn).query_params
        Plug.Conn.send_resp(conn, 200, "<ListBucketResult><Key>#{prefix}a.jpg</Key></ListBucketResult>")

      %{method: "DELETE"} = conn ->
        send(self(), {:deleted, conn.request_path})
        Plug.Conn.send_resp(conn, 204, "")
    end)

    assert :ok = perform_job(DeleteObjects, %{prefixes: ["tasks/tsk_1/qa/", "tasks/tsk_1/demo/"]})
    assert_received {:deleted, "/rail_bucket/tasks/tsk_1/qa/a.jpg"}
    assert_received {:deleted, "/rail_bucket/tasks/tsk_1/demo/a.jpg"}
  end

  test "a bucket that refuses is tried again later, from the first prefix" do
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 503, "down"))

    assert {:error, {:storage_error, 503, "down"}} =
             perform_job(DeleteObjects, %{prefixes: ["tasks/tsk_1/qa/", "tasks/tsk_1/demo/"]})
  end
end
