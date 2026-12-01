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
      "good" -> {:ok, %{"common_name" => "dishbooks-mac-mini.access"}}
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

  test "a runner in a k8s host's pod is let in on its own token from a private network, never through Cloudflare", %{
    conn: conn,
    sandbox: sandbox
  } do
    RailTest.FakeKube.start()
    host = k8s_host()
    Repo.update!(Ecto.Changeset.change(sandbox, host_id: host.id, engine: :k8s))
    stub(Rail, :private_networks, fn -> ["10.4.0.0/14"] end)
    stub(Users, :verify_sandbox_access, fn "good" -> {:ok, %{"common_name" => "dishbooks-mac-mini.access"}} end)

    pod = Plug.Test.put_peer_data(conn, %{address: {10, 4, 1, 17}, port: 50_000, ssl_cert: nil})
    assert %Plug.Conn{state: :upgraded} = get(pod, ~p"/sandbox/socket")

    through =
      conn |> put_req_header("cf-ray", "8f00-ORD") |> put_req_header("cf-access-jwt-assertion", "good")

    assert through |> get(~p"/sandbox/socket") |> response(403)

    # It has no control socket to open: no token names it.
    assert pod |> put_req_header("x-rail-host-token", "") |> get(~p"/sandbox/socket/host") |> response(403)
  end

  describe "the host socket" do
    test "lets rail-host in through Cloudflare with its token and its service token's client ID", %{conn: conn} do
      {host, token} = mac_host(%{"access_client_id" => "dishbooks-mac-mini.access"})

      stub(Users, :verify_sandbox_access, fn
        "dishbooks-mac-mini" -> {:ok, %{"common_name" => "dishbooks-mac-mini.access"}}
        "other" -> {:ok, %{"common_name" => "other.access"}}
      end)

      through =
        conn
        |> put_req_header("cf-ray", "8f00-ORD")
        |> put_req_header("cf-connecting-ip", "203.0.113.7")
        |> put_req_header("x-rail-host-token", token)

      assert %Plug.Conn{state: :upgraded} =
               through |> put_req_header("cf-access-jwt-assertion", "dishbooks-mac-mini") |> get(~p"/sandbox/socket/host")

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

  describe "what rail-host fetches" do
    setup %{conn: conn} do
      {_host, token} = mac_host(%{"connection" => "private"})
      %{conn: put_req_header(conn, "x-rail-host-token", token)}
    end

    test "a project's default branch, as a tar, at the commit the host was told to cache", %{conn: conn} do
      clone = create_temp_git_repo(prefix: "rail_host_archive")
      git!(clone, ["update-ref", "refs/remotes/origin/main", "HEAD"])
      {head, 0} = Rail.Tools.run("git", ["rev-parse", "HEAD"], cd: clone)
      head = String.trim(head)
      key = "HA#{System.unique_integer([:positive])}"

      {:ok, project} =
        Rail.Projects.create_project(system_scope(), %{
          name: "Archive",
          github_repo: "example/#{key}",
          github_installation_id: 1,
          key: key,
          default_branch: "main",
          clone_path: clone,
          platform_settings: [%{platform: :ios, toolchain_command: "bin/setup"}]
        })

      archived = get(conn, ~p"/sandbox/socket/host/archive?project=#{project.id}&commit=#{head}")
      assert archived.status == 200
      assert ["application/x-tar"] = get_resp_header(archived, "content-type")
      assert archived.resp_body =~ "tracked.txt"

      other = String.duplicate("0", 40)
      assert conn |> get(~p"/sandbox/socket/host/archive?project=#{project.id}&commit=#{other}") |> response(404)
      assert conn |> get(~p"/sandbox/socket/host/archive?project=#{project.id}") |> response(404)

      assert conn
             |> put_req_header("x-rail-host-token", "nope")
             |> get(~p"/sandbox/socket/host/archive?project=#{project.id}&commit=#{head}")
             |> response(403)
    end

    test "Rail's darwin runner, sent again only when the host's differs", %{conn: conn} do
      dir = Path.join(System.tmp_dir!(), "rail_runner_dir_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(dir) end)
      stub(Rail, :runner_dir, fn -> dir end)
      assert conn |> get(~p"/sandbox/socket/host/runner") |> response(404)

      File.mkdir_p!(Path.join(dir, "darwin-arm64"))
      File.write!(Path.join([dir, "darwin-arm64", "rail-runner"]), "runner")
      fetched = get(conn, ~p"/sandbox/socket/host/runner")
      assert response(fetched, 200) == "runner"
      etag = ~s("#{Base.encode16(:crypto.hash(:sha256, "runner"), case: :lower)}")
      assert [^etag] = get_resp_header(fetched, "etag")

      assert conn |> put_req_header("if-none-match", etag) |> get(~p"/sandbox/socket/host/runner") |> response(304)

      assert conn
             |> put_req_header("x-rail-host-token", "nope")
             |> get(~p"/sandbox/socket/host/runner")
             |> response(403)
    end
  end
end
