defmodule Rail.Storage.Clients.ObjectStorage do
  @moduledoc """
  Puts and gets one object in Rail's private bucket over the S3 API: Cloudflare R2, Google Cloud Storage (its XML API)
  or Amazon S3, whichever the configured endpoint names. With an access key set, Req signs each request with SigV4.
  With none, Rail sends Goth's token instead, which GCS takes, so on Google Cloud there is no key to hold.
  """

  @doc "Stores `body` under `key` as `content_type`."
  def put_object(key, content_type, body) when is_binary(key) and is_binary(body) do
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

  @doc "Deletes the object under `key`; one already gone is deleted too."
  def delete_object(key) when is_binary(key) do
    case request(method: :delete, url: key) do
      {:ok, %{status: status}} when status in [200, 204, 404] -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:storage_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The keys of every object under `prefix`, as `{:ok, keys}`, following the listing's pages."
  def list_keys(prefix, token \\ nil) when is_binary(prefix) do
    params = Enum.reject([{"list-type", "2"}, {"prefix", prefix}, {"continuation-token", token}], &is_nil(elem(&1, 1)))

    case request(method: :get, url: "", params: params) do
      {:ok, %{status: 200, body: body}} -> page(prefix, body)
      {:ok, %{status: status, body: body}} -> {:error, {:storage_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp page(prefix, body) do
    keys = for [_tag, key] <- Regex.scan(~r{<Key>([^<]*)</Key>}, body), do: unescape(key)

    case Regex.run(~r{<NextContinuationToken>([^<]*)</NextContinuationToken>}, body) do
      [_tag, token] -> with {:ok, more} <- list_keys(prefix, unescape(token)), do: {:ok, keys ++ more}
      nil -> {:ok, keys}
    end
  end

  defp unescape(text) do
    text
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&apos;", "'")
    |> String.replace("&amp;", "&")
  end

  defp request(options) do
    config = Application.get_env(:rail, :object_storage, [])

    with {:ok, auth} <- auth(config) do
      [
        base_url: "#{String.trim_trailing(config[:endpoint] || "", "/")}/#{config[:bucket]}",
        decode_body: false
      ]
      |> Keyword.merge(auth)
      |> Keyword.merge(options)
      |> Req.request(Keyword.get(config, :req_options, []))
    end
  end

  defp auth(config) do
    if config[:access_key_id] in [nil, ""] do
      with {:ok, token} <- token(), do: {:ok, auth: {:bearer, token}}
    else
      {:ok,
       aws_sigv4: [
         access_key_id: config[:access_key_id],
         secret_access_key: config[:secret_access_key],
         service: :s3,
         region: config[:region] || "auto"
       ]}
    end
  end

  defp token do
    case Goth.fetch(Rail.Goth) do
      {:ok, %{token: token}} -> {:ok, token}
      {:error, reason} -> {:error, {:goth_unavailable, reason}}
    end
  catch
    :exit, reason -> {:error, {:goth_unavailable, reason}}
  end

  defp content_type(%{headers: %{"content-type" => [type | _rest]}}), do: type
  defp content_type(_unsaid), do: "application/octet-stream"
end
