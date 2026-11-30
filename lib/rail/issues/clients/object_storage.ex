defmodule Rail.Issues.Clients.ObjectStorage do
  @moduledoc """
  Puts and gets one object in Rail's private bucket over the S3 API, with Req's own SigV4 signing: Cloudflare R2,
  Google Cloud Storage (its XML API, with HMAC keys) or Amazon S3, whichever the configured endpoint names.
  """

  @doc "Stores `body` under `key` as `content_type`."
  def put_object(key, content_type, body) when is_binary(key) and is_binary(body) do
    # A store answers a large file's upload only once it has all of it, which takes longer than Req's 15 seconds.
    case request(
           method: :put,
           url: key,
           headers: [content_type: content_type],
           body: body,
           receive_timeout: to_timeout(minute: 2)
         ) do
      {:ok, %{status: 200}} -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:storage_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The object under `key`, as `{:ok, content_type, body}`, or `{:error, :not_found}`."
  def get_object(key) when is_binary(key) do
    case request(method: :get, url: key) do
      {:ok, %{status: 200} = response} -> {:ok, content_type(response), response.body}
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:ok, %{status: status, body: body}} -> {:error, {:storage_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp request(options) do
    config = Application.get_env(:rail, :object_storage, [])

    [
      base_url: "#{String.trim_trailing(config[:endpoint] || "", "/")}/#{config[:bucket]}",
      aws_sigv4: [
        access_key_id: config[:access_key_id],
        secret_access_key: config[:secret_access_key],
        service: :s3,
        region: config[:region] || "auto"
      ],
      decode_body: false
    ]
    |> Keyword.merge(options)
    |> Req.request(Keyword.get(config, :req_options, []))
  end

  defp content_type(%{headers: %{"content-type" => [type | _rest]}}), do: type
  defp content_type(_unsaid), do: "application/octet-stream"
end
