defmodule Rail.Tools.Utils.SandboxImageTest do
  use Rail.DataCase, async: true

  import Rail.Tools.Utils.SandboxImage

  alias Rail.Tools.Clients.Docker

  @registry "us-central1-docker.pkg.dev/dishbooks-shared/rail-sandboxes"
  @digest "sha256:" <> String.duplicate("ab", 32)

  test "a project's image is pulled and pinned by the digest its registry gave" do
    test_pid = self()

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/images/create"} ->
          send(
            test_pid,
            {:pulled, URI.decode_query(conn.query_string), Plug.Conn.get_req_header(conn, "x-registry-auth")}
          )

          # Docker answers a pull 200 at once and says how it went in its progress, a line each.
          Plug.Conn.send_resp(
            conn,
            200,
            ~s({"status":"Pulling from rail-sandboxes/foo"}\n{"status":"Digest: #{@digest}"})
          )

        {"GET", "/images/" <> _ref} ->
          Req.Test.json(conn, %{
            "Id" => "sha256:local",
            "RepoDigests" => ["mirror.example/foo@sha256:other", "#{@registry}/foo@#{@digest}"]
          })
      end
    end)

    assert pin_image("#{@registry}/foo:main") == {:ok, "#{@registry}/foo@#{@digest}"}
    assert_received {:pulled, %{"fromImage" => "#{@registry}/foo:main"}, []}
  end

  test "Artifact Registry is pulled from as Rail's own Google identity" do
    stub(Rail, :goth_enabled?, fn -> true end)
    stub(Goth, :fetch, fn Rail.Goth -> {:ok, %{token: "ya29.token"}} end)
    test_pid = self()

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/images/create"} ->
          send(test_pid, {:auth, Plug.Conn.get_req_header(conn, "x-registry-auth")})
          Plug.Conn.send_resp(conn, 200, ~s({"status":"Downloaded newer image"}))

        {"GET", "/images/" <> _ref} ->
          Req.Test.json(conn, %{"Id" => "sha256:local", "RepoDigests" => ["#{@registry}/foo@#{@digest}"]})
      end
    end)

    assert {:ok, _pinned} = pin_image("#{@registry}/foo:main")
    assert_received {:auth, [auth]}

    assert auth |> Base.url_decode64!() |> Jason.decode!() == %{
             "username" => "oauth2accesstoken",
             "password" => "ya29.token",
             "serveraddress" => "us-central1-docker.pkg.dev"
           }
  end

  test "with no Google identity to pull as, nothing is pulled" do
    stub(Rail, :goth_enabled?, fn -> true end)
    Req.Test.stub(Docker, fn conn -> flunk("asked Docker #{conn.method} #{conn.request_path}") end)

    stub(Goth, :fetch, fn Rail.Goth -> {:error, :no_credentials} end)
    assert pin_image("#{@registry}/foo:main") == {:error, {:goth_unavailable, :no_credentials}}

    stub(Goth, :fetch, fn Rail.Goth -> exit(:timeout) end)
    assert pin_image("#{@registry}/foo:main") == {:error, {:goth_unavailable, :timeout}}
  end

  test "a registry image whose pull fails part way is that failure, not whatever this host had under its tag" do
    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/images/create"} ->
          Plug.Conn.send_resp(conn, 200, ~s({"status":"Pulling"}\n{"error":"manifest unknown","errorDetail":{}}))

        {"GET", "/images/" <> _ref} ->
          Req.Test.json(conn, %{"Id" => "sha256:stale", "RepoDigests" => []})
      end
    end)

    assert pin_image("#{@registry}/foo:main") == {:error, {:pull_failed, "manifest unknown"}}
  end

  test "an image this host built itself, which no registry gives, is pinned by its id" do
    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/images/create"} ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "pull access denied for foo-sandbox"})

        {"GET", "/images/foo-sandbox:latest/json"} ->
          Req.Test.json(conn, %{"Id" => "sha256:local", "RepoDigests" => []})
      end
    end)

    assert pin_image("foo-sandbox:latest") == {:ok, "sha256:local"}
  end

  test "an image that is nowhere starts nothing" do
    Req.Test.stub(Docker, fn conn ->
      conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "No such image"})
    end)

    assert {:error, {:docker_api_error, 404, _body}} = pin_image("foo-sandbox:latest")
  end

  test "a pinned image this host no longer has is pulled again by its digest, and one it has is left alone" do
    test_pid = self()
    pinned = "#{@registry}/foo@#{@digest}"
    {:ok, pulled?} = Agent.start_link(fn -> false end)

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/images/" <> _ref} ->
          if Agent.get(pulled?, & &1),
            do: Req.Test.json(conn, %{"Id" => "sha256:local"}),
            else: conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "No such image"})

        {"POST", "/images/create"} ->
          send(test_pid, {:pulled, URI.decode_query(conn.query_string)})
          Agent.update(pulled?, fn _pulled -> true end)
          Plug.Conn.send_resp(conn, 200, ~s({"status":"Downloaded newer image"}))
      end
    end)

    assert ensure_image(pinned) == :ok
    assert_received {:pulled, %{"fromImage" => ^pinned}}

    assert ensure_image(pinned) == :ok
    refute_received {:pulled, _query}
  end

  test "a Docker that can't say whether it has a pinned image starts nothing" do
    Req.Test.stub(Docker, fn conn -> conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"message" => "busy"}) end)

    assert ensure_image("#{@registry}/foo@#{@digest}") == {:error, {:docker_api_error, 500, %{"message" => "busy"}}}
  end
end
