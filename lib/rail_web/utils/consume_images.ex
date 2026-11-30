defmodule RailWeb.Utils.ConsumeImages do
  @moduledoc """
  Takes the pictures out of a text box's upload to send, in the order they sat in the box.
  """

  import Phoenix.LiveView, only: [consume_uploaded_entries: 3]

  @doc """
  Consumes every entry of the upload `name` and returns each as `%{name:, data:}`, in the box's order.
  """
  def consume_images(socket, name) do
    # Consumed last-added first, so they are put back in the order they sat in the box.
    order = socket.assigns.uploads[name].entries |> Enum.with_index() |> Map.new(fn {entry, i} -> {entry.ref, i} end)

    socket
    |> consume_uploaded_entries(name, fn %{path: path}, entry ->
      {:ok, {order[entry.ref], %{name: entry.client_name, data: File.read!(path)}}}
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end
end
