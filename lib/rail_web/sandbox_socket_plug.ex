defmodule RailWeb.SandboxSocketPlug do
  @moduledoc "All `RailWeb.SandboxListener` serves: the sandbox socket, and a 404 for anything else."
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "GET", path_info: ["sandbox", "socket"]} = conn, _opts),
    do: RailWeb.SandboxSocketController.connect(conn, %{})

  def call(%Plug.Conn{} = conn, _opts), do: Plug.Conn.send_resp(conn, 404, "")
end
