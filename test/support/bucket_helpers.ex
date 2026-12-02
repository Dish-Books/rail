defmodule RailTest.BucketHelpers do
  @moduledoc """
  An in-memory bucket standing in for Rail's over the S3 API, for tests that put, get, list and delete objects.
  """

  alias Rail.Storage.Clients.ObjectStorage

  @doc """
  Stubs Rail's bucket for the calling test with one holding `objects`, a map of key to `{content_type, body}`, and
  returns it for `bucket_objects/1` and `put_bucket_object/4`.
  """
  def stub_bucket(objects \\ %{}) do
    {:ok, bucket} = Agent.start_link(fn -> objects end)
    Req.Test.stub(ObjectStorage, &serve(bucket, &1))
    bucket
  end

  @doc """
  What `bucket` holds, as a map of key to `{content_type, body}`.
  """
  def bucket_objects(bucket), do: Agent.get(bucket, & &1)

  @doc """
  Puts `body` in `bucket` under `key` as `content_type`, as Rail's own put would.
  """
  def put_bucket_object(bucket, key, content_type, body),
    do: Agent.update(bucket, &Map.put(&1, key, {content_type, body}))

  @doc """
  Takes `key` out of `bucket`, as a bucket that lost an object would have it.
  """
  def delete_bucket_object(bucket, key), do: Agent.update(bucket, &Map.delete(&1, key))

  defp serve(bucket, conn) do
    conn = Plug.Conn.fetch_query_params(conn)
    key = conn.request_path |> String.replace_prefix("/rail_bucket", "") |> String.trim_leading("/") |> URI.decode()

    case {conn.method, key} do
      {"GET", ""} ->
        prefix = conn.query_params["prefix"] || ""
        keys = bucket |> Agent.get(&Map.keys/1) |> Enum.filter(&String.starts_with?(&1, prefix)) |> Enum.sort()
        contents = Enum.map_join(keys, &"<Contents><Key>#{Plug.HTML.html_escape(&1)}</Key></Contents>")
        Plug.Conn.send_resp(conn, 200, "<ListBucketResult>#{contents}</ListBucketResult>")

      {"PUT", key} ->
        {:ok, body, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
        [content_type | _rest] = Plug.Conn.get_req_header(conn, "content-type")
        put_bucket_object(bucket, key, content_type, body)
        Plug.Conn.send_resp(conn, 200, "")

      {"GET", key} ->
        case Agent.get(bucket, &Map.get(&1, key)) do
          {content_type, body} ->
            conn |> Plug.Conn.put_resp_header("content-type", content_type) |> Plug.Conn.send_resp(200, body)

          nil ->
            Plug.Conn.send_resp(conn, 404, "")
        end

      {"DELETE", key} ->
        delete_bucket_object(bucket, key)
        Plug.Conn.send_resp(conn, 204, "")
    end
  end
end
