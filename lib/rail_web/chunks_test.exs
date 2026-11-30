defmodule RailWeb.ChunksTest do
  use RailWeb.ConnCase, async: true

  test "each piece goes out as a chunk, and a halted collection leaves nothing", %{conn: conn} do
    conn = Plug.Conn.send_chunked(conn, 200)

    assert %RailWeb.Chunks{conn: %Plug.Conn{resp_body: "one two"} = conn} =
             Enum.into(["one ", "two"], %RailWeb.Chunks{conn: conn})

    {_acc, collect} = Collectable.into(%RailWeb.Chunks{conn: conn})
    assert collect.(:anything, :halt) == :ok
  end
end
