defmodule Rail.Tools.Actions.EnsureSandboxNetworkTest do
  use Rail.DataCase, async: true

  alias Rail.Tools
  alias Rail.Tools.Clients.Docker

  test "makes the sandbox network once: a bridge of its own whose sandboxes cannot reach each other" do
    test_pid = self()

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/networks/rail-sandboxes"} ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "network not found"})

        {"POST", "/networks/create"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:created, Jason.decode!(body)})
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"Id" => "n1"})
      end
    end)

    assert :ok = Tools.ensure_sandbox_network()

    assert_received {:created,
                     %{
                       "Name" => "rail-sandboxes",
                       "Driver" => "bridge",
                       "IPAM" => %{"Config" => [%{"Subnet" => "172.30.0.0/24", "Gateway" => "172.30.0.1"}]},
                       "Options" => %{
                         "com.docker.network.bridge.name" => "rail-sandboxes",
                         "com.docker.network.bridge.enable_icc" => "false"
                       }
                     }}

    Req.Test.stub(Docker, fn %{request_path: "/networks/rail-sandboxes"} = conn ->
      Req.Test.json(conn, %{"Id" => "n1"})
    end)

    assert :ok = Tools.ensure_sandbox_network()

    Req.Test.stub(Docker, &Req.Test.transport_error(&1, :econnrefused))
    assert {:error, %Req.TransportError{}} = Tools.ensure_sandbox_network()
  end
end
