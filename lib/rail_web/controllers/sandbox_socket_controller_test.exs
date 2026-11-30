defmodule RailWeb.SandboxSocketControllerTest do
  use RailWeb.ConnCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Repo
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Users

  setup %{conn: conn, project: project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Socket"})
    {:ok, task} = Pipeline.create_task(issue, :review)
    token = "token-#{System.unique_integer([:positive])}"

    sandbox =
      Repo.insert!(%Sandbox{
        task_id: task.id,
        engine: :docker,
        image: "rail-sandbox:latest",
        volume: "rail-socket",
        status: :starting,
        container_id: "c1",
        token_hash: :crypto.hash(:sha256, token)
      })

    # Plug keeps the host out of its headers, and the upgrade looks for it there, as a server would have it.
    conn =
      %{conn | req_headers: [{"host", "localhost"} | conn.req_headers]}
      |> put_req_header("connection", "upgrade")
      |> put_req_header("upgrade", "websocket")
      |> put_req_header("sec-websocket-version", "13")
      |> put_req_header("sec-websocket-key", Base.encode64(:crypto.strong_rand_bytes(16)))
      |> put_req_header("x-rail-sandbox-token", token)

    %{conn: conn, sandbox: sandbox}
  end

  test "a runner on Rail's own host is let in on its sandbox's token alone", %{conn: conn} do
    reject(Users, :verify_sandbox_access, 1)
    assert %Plug.Conn{state: :upgraded} = get(conn, ~p"/sandbox/socket")
  end

  test "a runner reaching Rail's port directly from elsewhere is refused, whatever its token", %{conn: conn} do
    reject(Users, :verify_sandbox_access, 1)

    for address <- [{10, 0, 0, 7}, {0, 0, 0, 0, 0, 0, 0, 2}, {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 7}] do
      direct = Plug.Test.put_peer_data(conn, %{address: address, port: 50_000, ssl_cert: nil})
      assert direct |> get(~p"/sandbox/socket") |> response(403)
    end

    for address <- [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}, {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}] do
      local = Plug.Test.put_peer_data(conn, %{address: address, port: 50_000, ssl_cert: nil})
      assert %Plug.Conn{state: :upgraded} = get(local, ~p"/sandbox/socket")
    end
  end

  test "a token no live sandbox was started with is refused", %{conn: conn} do
    assert conn |> put_req_header("x-rail-sandbox-token", "nope") |> get(~p"/sandbox/socket") |> response(403)
  end

  test "a runner that came through Cloudflare needs the sandbox socket app's token as well", %{conn: conn} do
    stub(Users, :verify_sandbox_access, fn
      "good" -> {:ok, %{"common_name" => "ice.access"}}
      _other -> {:error, :invalid_assertion}
    end)

    through = put_req_header(conn, "cf-ray", "8f00-ORD")

    assert %Plug.Conn{state: :upgraded} =
             through |> put_req_header("cf-access-jwt-assertion", "good") |> get(~p"/sandbox/socket")

    assert through |> put_req_header("cf-access-jwt-assertion", "bad") |> get(~p"/sandbox/socket") |> response(403)
    assert through |> get(~p"/sandbox/socket") |> response(403)
  end

  test "a runner may come from a private network Rail names, and from nowhere else without Cloudflare", %{conn: conn} do
    stub(Rail, :private_networks, fn -> ["10.0.0.0/8", "fd00::/8", "nonsense", "10.0.0.0/99"] end)

    for address <- [{10, 1, 2, 3}, {0, 0, 0, 0, 0, 0xFFFF, 0x0A01, 0x0203}, {0xFD12, 0, 0, 0, 0, 0, 0, 1}] do
      private = Plug.Test.put_peer_data(conn, %{address: address, port: 50_000, ssl_cert: nil})
      assert %Plug.Conn{state: :upgraded} = get(private, ~p"/sandbox/socket")
    end

    for address <- [{192, 168, 1, 2}, {0xFE80, 0, 0, 0, 0, 0, 0, 1}] do
      elsewhere = Plug.Test.put_peer_data(conn, %{address: address, port: 50_000, ssl_cert: nil})
      assert elsewhere |> get(~p"/sandbox/socket") |> response(403)
    end
  end

  test "under Docker a runner may come from the sandbox network, through the socket's own listener, which serves nothing else",
       %{conn: conn} do
    stub(Rail, :sandbox_runtime, fn -> :docker end)
    on_network = Plug.Test.put_peer_data(conn, %{address: {172, 30, 0, 9}, port: 50_000, ssl_cert: nil})

    assert %Plug.Conn{state: :upgraded} =
             RailWeb.SandboxSocketPlug.call(%{on_network | method: "GET", path_info: ["sandbox", "socket"]}, [])

    assert %Plug.Conn{status: 404} =
             RailWeb.SandboxSocketPlug.call(%{on_network | method: "GET", path_info: ["issues"]}, [])

    assert RailWeb.SandboxSocketPlug.init(:none) == :none

    # A host's socket takes no sandbox, and the network is no one's under the local runtime.
    {_host, token} = mac_host(%{"connection" => "private"})
    assert on_network |> put_req_header("x-rail-host-token", token) |> get(~p"/sandbox/socket/host") |> response(403)

    stub(Rail, :sandbox_runtime, fn -> :local end)
    assert on_network |> get(~p"/sandbox/socket") |> response(403)
  end

  test "a runner on a Mac host is let in only with its host's token beside its own", %{conn: conn, sandbox: sandbox} do
    {host, host_token} = mac_host()
    Repo.update!(Ecto.Changeset.change(sandbox, host_id: host.id, engine: :mac))

    assert conn |> get(~p"/sandbox/socket") |> response(403)
    assert conn |> put_req_header("x-rail-host-token", "nope") |> get(~p"/sandbox/socket") |> response(403)

    assert %Plug.Conn{state: :upgraded} =
             conn |> put_req_header("x-rail-host-token", host_token) |> get(~p"/sandbox/socket")
  end

  describe "the host socket" do
    test "lets rail-host in through Cloudflare with its token and its service token's client ID", %{conn: conn} do
      {host, token} = mac_host(%{"access_client_id" => "ice.access"})

      stub(Users, :verify_sandbox_access, fn
        "ice" -> {:ok, %{"common_name" => "ice.access"}}
        "other" -> {:ok, %{"common_name" => "other.access"}}
      end)

      through =
        conn
        |> put_req_header("cf-ray", "8f00-ORD")
        |> put_req_header("cf-connecting-ip", "203.0.113.7")
        |> put_req_header("x-rail-host-token", token)

      assert %Plug.Conn{state: :upgraded} =
               through |> put_req_header("cf-access-jwt-assertion", "ice") |> get(~p"/sandbox/socket/host")

      assert through
             |> put_req_header("cf-access-jwt-assertion", "other")
             |> get(~p"/sandbox/socket/host")
             |> response(403)

      assert through |> get(~p"/sandbox/socket/host") |> response(403)
      assert host.connection == :access
    end

    test "a private host comes from a private address, and an unknown token gets nowhere", %{conn: conn} do
      {host, token} = mac_host(%{"connection" => "private"})
      conn = put_req_header(conn, "x-rail-host-token", token)

      assert %Plug.Conn{state: :upgraded} = get(conn, ~p"/sandbox/socket/host")
      assert conn |> put_req_header("x-rail-host-token", "nope") |> get(~p"/sandbox/socket/host") |> response(403)

      direct = Plug.Test.put_peer_data(conn, %{address: {192, 168, 1, 2}, port: 50_000, ssl_cert: nil})
      assert direct |> get(~p"/sandbox/socket/host") |> response(403)
      assert host.connection == :private
    end
  end
end
