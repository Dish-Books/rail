defmodule RailWeb.SandboxSocketController do
  use RailWeb, :controller

  alias Rail.Tools
  alias Rail.Tools.HostSocket
  alias Rail.Tools.RunnerSocket
  alias Rail.Users

  # Rail closes a socket it has heard nothing on for this long; the runner and rail-host ping well inside it.
  @timeout_ms 60_000

  # A sandbox's runner may come from the sandbox network as well, through the socket's own listener on its gateway.
  def connect(conn, _params) do
    with {:ok, via} <- via(conn, sandbox_networks() ++ Rail.private_networks()),
         {:ok, state} <- RunnerSocket.connect(conn.req_headers, via) do
      conn
      |> WebSockAdapter.upgrade(RunnerSocket, state, timeout: @timeout_ms)
      |> halt()
    else
      _refused -> send_resp(conn, 403, "")
    end
  end

  def host(conn, _params) do
    with {:ok, via} <- via(conn, Rail.private_networks()),
         {:ok, state} <- HostSocket.connect(conn.req_headers, via, address(conn, via)) do
      conn
      |> WebSockAdapter.upgrade(HostSocket, state, timeout: @timeout_ms)
      |> halt()
    else
      _refused -> send_resp(conn, 403, "")
    end
  end

  # A project's default branch, as a tar, at the commit a Mac host was told to build its cache at.
  def archive(conn, %{"project" => project_id, "commit" => commit}) when is_binary(project_id) and is_binary(commit) do
    with {:ok, _host} <- authorized(conn),
         {:ok, clone_path} <- Tools.host_archive_clone(project_id, commit) || :not_found do
      conn = conn |> put_resp_header("content-type", "application/x-tar") |> send_chunked(200)
      sink = %RailWeb.Chunks{conn: conn}

      {%RailWeb.Chunks{conn: conn}, _code} =
        Tools.run("git", ["archive", "--format=tar", commit], cd: clone_path, into: sink)

      conn
    else
      :not_found -> send_resp(conn, 404, "")
      _refused -> send_resp(conn, 403, "")
    end
  end

  def archive(conn, _params), do: send_resp(conn, 404, "")

  # The runner a Mac host starts as each sandbox's user: Rail's own darwin build, so the two always speak the same
  # protocol. The host sends the SHA-256 of the one it has, and gets nothing new while it matches.
  def runner(conn, _params) do
    case authorized(conn) do
      {:ok, _host} ->
        case File.read(Path.join([Rail.runner_dir(), "darwin-arm64", "rail-runner"])) do
          {:ok, binary} ->
            etag = ~s("#{Base.encode16(:crypto.hash(:sha256, binary), case: :lower)}")

            if etag in get_req_header(conn, "if-none-match"),
              do: send_resp(conn, 304, ""),
              else:
                conn
                |> put_resp_header("etag", etag)
                |> put_resp_header("content-type", "application/octet-stream")
                |> send_resp(200, binary)

          {:error, _reason} ->
            send_resp(conn, 404, "")
        end

      _refused ->
        send_resp(conn, 403, "")
    end
  end

  defp authorized(conn) do
    with {:ok, via} <- via(conn, Rail.private_networks()), do: HostSocket.authorize(conn.req_headers, via)
  end

  # A request from loopback or a private network is let in on its own token. Any other must come through Cloudflare
  # and carry the sandbox socket app's token: a direct connection could leave `Cf-Ray` off, so the socket's own peer
  # decides, not anything a proxy header says.
  defp via(conn, networks) do
    case {get_req_header(conn, "cf-ray"), get_req_header(conn, "cf-access-jwt-assertion")} do
      {[], _assertion} ->
        if private?(Plug.Conn.get_peer_data(conn).address, networks), do: {:ok, :private}, else: {:error, :not_private}

      {_cloudflare, [assertion | _rest]} ->
        with {:ok, claims} <- Users.verify_sandbox_access(assertion), do: {:ok, {:access, claims["common_name"]}}

      {_cloudflare, []} ->
        {:error, :no_assertion}
    end
  end

  defp address(conn, {:access, _client_id}), do: conn |> get_req_header("cf-connecting-ip") |> List.first()

  defp address(conn, :private),
    do: conn |> Plug.Conn.get_peer_data() |> Map.fetch!(:address) |> :inet.ntoa() |> to_string()

  defp sandbox_networks, do: if(Rail.sandbox_runtime() == :docker, do: [Rail.sandbox_network().subnet], else: [])

  defp private?({0, 0, 0, 0, 0, 0xFFFF, a, b}, networks),
    do: private?({div(a, 256), rem(a, 256), div(b, 256), rem(b, 256)}, networks)

  defp private?(address, networks), do: loopback?(address) or Enum.any?(networks, &within?(address, &1))

  defp loopback?({127, _b, _c, _d}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_address), do: false

  defp within?(address, cidr) do
    with [ip, bits] <- String.split(cidr, "/"),
         {:ok, network} <- ip |> String.to_charlist() |> :inet.parse_address(),
         {bits, ""} <- Integer.parse(bits),
         true <- tuple_size(network) == tuple_size(address) and bits in 0..bit_size(bits(address)) do
      <<want::bitstring-size(^bits), _rest::bitstring>> = bits(network)
      <<have::bitstring-size(^bits), _rest::bitstring>> = bits(address)
      want == have
    else
      _not_within -> false
    end
  end

  defp bits(address) when tuple_size(address) == 4, do: for(part <- Tuple.to_list(address), into: <<>>, do: <<part::8>>)
  defp bits(address), do: for(part <- Tuple.to_list(address), into: <<>>, do: <<part::16>>)
end
