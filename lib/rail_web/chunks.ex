defmodule RailWeb.Chunks do
  @moduledoc """
  A chunked response as something `System.cmd/3`'s `:into` takes, so a command's output goes out as it comes rather
  than all at once at its end. Collect into `%RailWeb.Chunks{conn: conn}` after `Plug.Conn.send_chunked/2`; the result
  holds the conn.
  """
  defstruct [:conn]

  defimpl Collectable do
    def into(chunks) do
      {chunks,
       fn
         %{conn: conn} = acc, {:cont, data} ->
           {:ok, conn} = Plug.Conn.chunk(conn, data)
           %{acc | conn: conn}

         acc, :done ->
           acc

         _acc, :halt ->
           :ok
       end}
    end
  end
end
