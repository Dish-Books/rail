defmodule RailWeb.TriageImageController do
  @moduledoc false
  use RailWeb, :controller

  alias Rail.Triage

  def show(conn, %{"message_id" => message_id, "file_id" => file_id}) do
    case Triage.get_triage_image(conn.assigns.current_scope, message_id, file_id) do
      {:ok, mimetype, body} ->
        conn
        |> put_resp_content_type(mimetype, nil)
        |> put_resp_header("cache-control", "private, max-age=3600")
        |> put_resp_header("x-content-type-options", "nosniff")
        |> put_resp_header("content-security-policy", "sandbox")
        |> put_resp_header("accept-ranges", "bytes")
        |> send_range(body)

      {:error, _unavailable} ->
        send_resp(conn, 404, "Not found")
    end
  end

  defp send_range(conn, body) do
    size = byte_size(body)

    case conn |> get_req_header("range") |> range(size) do
      :whole ->
        send_resp(conn, 200, body)

      {first, last} ->
        conn
        |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
        |> send_resp(206, binary_part(body, first, last - first + 1))

      :unsatisfiable ->
        conn |> put_resp_header("content-range", "bytes */#{size}") |> send_resp(416, "")
    end
  end

  defp range(["bytes=" <> spec], size) do
    case Regex.run(~r/\A(\d*)-(\d*)\z/, spec, capture: :all_but_first) do
      ["", ""] -> :unsatisfiable
      ["", suffix] -> suffix |> String.to_integer() |> suffix_range(size)
      [first, ""] -> bounded(String.to_integer(first), size - 1, size)
      [first, last] -> bounded(String.to_integer(first), String.to_integer(last), size)
      nil -> :whole
    end
  end

  defp range(_none, _size), do: :whole

  defp suffix_range(length, size) when length > 0 and size > 0, do: {max(size - length, 0), size - 1}
  defp suffix_range(_length, _size), do: :unsatisfiable

  defp bounded(first, last, size) when first <= last and first < size, do: {first, min(last, size - 1)}
  defp bounded(_first, _last, _size), do: :unsatisfiable
end
