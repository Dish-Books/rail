defmodule Rail.Tools.Clients.KubeTest do
  # One test points the client at a proxy through the app's env, so none of this runs beside another test.
  use Rail.DataCase, async: false

  alias Rail.Tools.Clients.Kube

  @fixtures Path.expand("../../../../test/fixtures/kube", __DIR__)

  setup {Req.Test, :verify_on_exit!}

  setup do
    stub(Rail, :goth_enabled?, fn -> true end)
    stub(Goth, :fetch, fn Rail.Goth -> {:ok, %Goth.Token{token: "ya29.rail"}} end)
    :ok
  end

  test "a claim is created in its namespace as Rail's Google identity" do
    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert {"POST", "/api/v1/namespaces/rail/persistentvolumeclaims"} = {conn.method, conn.request_path}
      assert ["Bearer ya29.rail"] = Plug.Conn.get_req_header(conn, "authorization")
      assert ["application/json"] = Plug.Conn.get_req_header(conn, "content-type")
      assert %{"kind" => "PersistentVolumeClaim"} = Jason.decode!(body)
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-sbx"}})
    end)

    assert {:ok, %{"metadata" => %{"name" => "rail-sbx"}}} = Kube.create_pvc("rail", %{"kind" => "PersistentVolumeClaim"})
  end

  test "the API's own errors come back as it said them" do
    Req.Test.expect(Kube, fn conn ->
      assert {"DELETE", "/api/v1/namespaces/rail/persistentvolumeclaims/gone"} = {conn.method, conn.request_path}
      conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "not found"})
    end)

    assert {:error, {:kube_api_error, 404, %{"message" => "not found"}}} = Kube.delete_pvc("rail", "gone")
  end

  test "a pod is created, read, and listed by its label" do
    Req.Test.expect(Kube, fn conn ->
      assert {"POST", "/api/v1/namespaces/rail/pods"} = {conn.method, conn.request_path}
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "p"}})
    end)

    Req.Test.expect(Kube, fn conn ->
      assert {"GET", "/api/v1/namespaces/rail/pods/p"} = {conn.method, conn.request_path}
      Req.Test.json(conn, %{"metadata" => %{"name" => "p"}})
    end)

    Req.Test.expect(Kube, fn conn ->
      assert {"GET", "/api/v1/namespaces/rail/pods", "labelSelector=railai.dev%2Fsandbox"} =
               {conn.method, conn.request_path, conn.query_string}

      Req.Test.json(conn, %{"items" => []})
    end)

    assert {:ok, %{"metadata" => %{"name" => "p"}}} = Kube.create_pod("rail", %{"kind" => "Pod"})
    assert {:ok, %{"metadata" => %{"name" => "p"}}} = Kube.get_pod("rail", "p")
    assert {:ok, %{"items" => []}} = Kube.list_pods("rail", "railai.dev/sandbox")
  end

  test "a pod is deleted with the grace its containers get after TERM" do
    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert {"DELETE", "/api/v1/namespaces/rail/pods/p"} = {conn.method, conn.request_path}
      assert %{"kind" => "DeleteOptions", "gracePeriodSeconds" => 10} = Jason.decode!(body)
      Req.Test.json(conn, %{})
    end)

    assert {:ok, %{}} = Kube.delete_pod("rail", "p", 10)
  end

  test "a request that never got there comes back as why" do
    Req.Test.expect(Kube, &Req.Test.transport_error(&1, :econnrefused))
    assert {:error, %Req.TransportError{reason: :econnrefused}} = Kube.get_pod("rail", "p")
  end

  test "with no Google token, nothing is asked of the cluster" do
    stub(Goth, :fetch, fn _name -> flunk("Goth is off") end)
    stub(Rail, :goth_enabled?, fn -> false end)
    assert {:error, :goth_disabled} = Kube.get_pod("rail", "p")

    stub(Rail, :goth_enabled?, fn -> true end)
    stub(Goth, :fetch, fn Rail.Goth -> {:error, :no_credentials} end)
    assert {:error, {:goth_unavailable, :no_credentials}} = Kube.get_pod("rail", "p")

    stub(Goth, :fetch, fn Rail.Goth -> exit(:timeout) end)
    assert {:error, {:goth_unavailable, :timeout}} = Kube.get_pod("rail", "p")
  end

  test "on a laptop, Rail asks a kubectl proxy on loopback, with no token" do
    stub(Goth, :fetch, fn _name -> flunk("a proxy needs no token") end)
    config = Application.get_env(:rail, :kube)

    Req.Test.expect(Kube, fn conn ->
      assert {"http", "127.0.0.1", 8001} = {Atom.to_string(conn.scheme), conn.host, conn.port}
      assert [] = Plug.Conn.get_req_header(conn, "authorization")
      Req.Test.json(conn, %{"metadata" => %{"name" => "p"}})
    end)

    Application.put_env(:rail, :kube, Keyword.put(config, :proxy, "http://127.0.0.1:8001"))
    on_exit(fn -> Application.put_env(:rail, :kube, config) end)
    assert {:ok, %{"metadata" => %{"name" => "p"}}} = Kube.get_pod("rail", "p")

    # Anywhere but this machine would carry the API in the clear.
    Application.put_env(:rail, :kube, Keyword.put(config, :proxy, "http://10.0.0.9:8001"))
    assert {:error, {:proxy_not_loopback, "http://10.0.0.9:8001"}} = Kube.get_pod("rail", "p")
  end

  test "in a cluster, Rail reaches the API server at the cluster's own address, trusting the cluster's CA" do
    [ca] = for {:Certificate, der, _info} <- :public_key.pem_decode(File.read!(Path.join(@fixtures, "ca.crt"))), do: der

    assert {:ok, %{server: "https://10.0.0.1:443", cacerts: [^ca]}} =
             Kube.cluster(service_host: "10.0.0.1", service_port: "443", service_account_dir: @fixtures)

    assert {:ok, %{server: "https://[fd00::1]:6443"}} =
             Kube.cluster(service_host: "fd00::1", service_port: "6443", service_account_dir: @fixtures)

    assert {:error, :enoent} = Kube.cluster(service_host: "10.0.0.1", service_account_dir: Path.join(@fixtures, "none"))

    # The suite runs in no cluster, so the environment names none.
    assert {:error, :not_in_cluster} = Kube.cluster([])
    assert {:error, :not_in_cluster} = Kube.cluster(service_host: nil)
  end
end
