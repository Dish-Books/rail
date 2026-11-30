defmodule Rail.Issues.Clients.R2 do
  @moduledoc """
  Reads Rail's old Cloudflare R2 bucket, over R2's S3 API with Req's own SigV4 signing, until everything in it has
  moved to GCS (`Rail.Issues.Workers.MoveAssetsToGcs`). Nothing is written to it any more.
  """

  @doc "Whether R2 is still configured: its account and bucket are set."
  def configured? do
    config = Application.get_env(:rail, :r2, [])
    is_binary(config[:account_id]) and is_binary(config[:bucket])
  end

  @doc """
  One page of the bucket's keys, after `continuation` (nil for the first), as `{:ok, keys, next}` with `next` nil on
  the last page.
  """
  def list_objects(continuation) do
    params = [{:"list-type", 2} | if(continuation, do: [{:"continuation-token", continuation}], else: [])]

    case request(method: :get, url: "", params: params) do
      {:ok, %{status: 200, body: xml}} ->
        keys = for [_all, key] <- Regex.scan(~r{<Key>([^<]*)</Key>}, xml), do: unescape(key)

        next =
          case Regex.run(~r{<NextContinuationToken>([^<]*)</NextContinuationToken>}, xml) do
            [_all, token] -> unescape(token)
            nil -> nil
          end

        {:ok, keys, next}

      {:ok, %{status: status, body: body}} ->
        {:error, {:r2_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The object under `key`, as `{:ok, content_type, body}`, or `{:error, :not_found}`."
  def get_object(key) when is_binary(key) do
    case request(method: :get, url: key) do
      {:ok, %{status: 200} = response} -> {:ok, content_type(response), response.body}
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:ok, %{status: status, body: body}} -> {:error, {:r2_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp request(options) do
    config = Application.get_env(:rail, :r2, [])

    [
      base_url: "https://#{config[:account_id]}.r2.cloudflarestorage.com/#{config[:bucket]}",
      aws_sigv4: [
        access_key_id: config[:access_key_id],
        secret_access_key: config[:secret_access_key],
        service: :s3,
        region: "auto"
      ],
      decode_body: false
    ]
    |> Keyword.merge(options)
    |> Req.request(Keyword.get(config, :req_options, []))
  end

  defp unescape(text) do
    text
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&apos;", "'")
    |> String.replace("&amp;", "&")
  end

  defp content_type(%{headers: %{"content-type" => [type | _rest]}}), do: type
  defp content_type(_unsaid), do: "application/octet-stream"
end
