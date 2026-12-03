defmodule Rail.Storage.Actions.DeleteObjectsTest do
  use Rail.DataCase, async: true

  alias Rail.Storage
  alias Rail.Storage.Clients.ObjectStorage

  test "deletes every object under a prefix, across the listing's pages" do
    Req.Test.expect(ObjectStorage, fn conn ->
      assert {"GET", "/rail_bucket", %{"list-type" => "2", "prefix" => "tasks/tsk_1/"}} =
               {conn.method, conn.request_path, Plug.Conn.fetch_query_params(conn).query_params}

      Plug.Conn.send_resp(conn, 200, """
      <ListBucketResult><Contents><Key>tasks/tsk_1/a&amp;b.png</Key></Contents>
      <NextContinuationToken>next&amp;1</NextContinuationToken></ListBucketResult>
      """)
    end)

    Req.Test.expect(ObjectStorage, fn conn ->
      assert %{"continuation-token" => "next&1"} = Plug.Conn.fetch_query_params(conn).query_params

      Plug.Conn.send_resp(
        conn,
        200,
        "<ListBucketResult><Contents><Key>tasks/tsk_1/c.html</Key></Contents></ListBucketResult>"
      )
    end)

    Req.Test.expect(ObjectStorage, 2, fn conn ->
      assert conn.method == "DELETE"
      send(self(), {:deleted, conn.request_path})
      Plug.Conn.send_resp(conn, if(String.ends_with?(conn.request_path, ".png"), do: 204, else: 404), "")
    end)

    assert :ok = Storage.delete_objects("tasks/tsk_1/")
    assert_received {:deleted, "/rail_bucket/tasks/tsk_1/a&b.png"}
    assert_received {:deleted, "/rail_bucket/tasks/tsk_1/c.html"}
  end

  test "a listing or a delete the bucket refuses says why" do
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 403, "denied"))
    assert {:error, {:storage_error, 403, "denied"}} = Storage.delete_objects("tasks/tsk_1/")

    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, "<Key>tasks/tsk_1/a.png</Key>"))
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 500, "boom"))
    assert {:error, {:storage_error, 500, "boom"}} = Storage.delete_objects("tasks/tsk_1/")

    Req.Test.expect(ObjectStorage, &Req.Test.transport_error(&1, :econnrefused))
    assert {:error, %Req.TransportError{}} = Storage.delete_objects("tasks/tsk_1/")

    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, "<Key>tasks/tsk_1/a.png</Key>"))
    Req.Test.expect(ObjectStorage, &Req.Test.transport_error(&1, :econnrefused))
    assert {:error, %Req.TransportError{}} = Storage.delete_objects("tasks/tsk_1/")
  end

  test "objects are put and got through the context" do
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))
    assert :ok = Storage.put_object("tasks/tsk_1/a.txt", "text/plain", "hi")

    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 404, ""))
    assert {:error, :not_found} = Storage.get_object("tasks/tsk_1/a.txt")
  end
end
