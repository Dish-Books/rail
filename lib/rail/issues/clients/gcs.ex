defmodule Rail.Issues.Clients.Gcs do
  @moduledoc """
  Puts and gets one object in Rail's private Google Cloud Storage bucket, over its XML API, on the token Goth holds.
  """

  @doc "Stores `body` under `key` as `content_type`."
  def put_object(key, content_type, body) when is_binary(key) and is_binary(body) do
    # A large file is answered only once all of it is stored, which takes longer than Req's 15 seconds.
    case request(
           method: :put,
           url: key,
           headers: [content_type: content_type],
           body: body,
           receive_timeout: to_timeout(minute: 2)
         ) do
      {:ok, %{status: 200}} -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:gcs_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The object under `key`, as `{:ok, content_type, body}`, or `{:error, :not_found}`."
  def get_object(key) when is_binary(key) do
    case request(method: :get, url: key) do
      {:ok, %{status: 200} = response} -> {:ok, content_type(response), response.body}
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:ok, %{status: status, body: body}} -> {:error, {:gcs_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Whether an object is under `key`, as `{:ok, boolean}`."
  def object_exists?(key) when is_binary(key) do
    case request(method: :head, url: key) do
      {:ok, %{status: 200}} -> {:ok, true}
      {:ok, %{status: 404}} -> {:ok, false}
      {:ok, %{status: status, body: body}} -> {:error, {:gcs_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  # No token from Goth is no request.
  defp request(options) do
    config = Application.get_env(:rail, :gcs, [])

    with {:ok, %{token: token}} <- Goth.fetch(Rail.Goth) do
      [base_url: "https://storage.googleapis.com/#{config[:bucket]}", auth: {:bearer, token}, decode_body: false]
      |> Keyword.merge(options)
      |> Req.request(Keyword.get(config, :req_options, []))
    end
  end

  defp content_type(%{headers: %{"content-type" => [type | _rest]}}), do: type
  defp content_type(_unsaid), do: "application/octet-stream"
end
