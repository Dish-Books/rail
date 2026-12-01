defmodule Rail.Tools.Clients.KubeTest do
  use Rail.DataCase, async: true

  alias Rail.Tools.Clients.Kube

  @fixtures Path.expand("../../../../test/fixtures/kube", __DIR__)

  test "each call goes to its path as Rail's Google identity, and the API's own errors come back as it said them" do
    test_pid = self()
    stub(Rail, :goth_enabled?, fn -> true end)
    stub(Goth, :fetch, fn Rail.Goth -> {:ok, %Goth.Token{token: "ya29.rail"}} end)

    Req.Test.stub(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        test_pid,
        {conn.method, conn.request_path, conn.query_string, Plug.Conn.get_req_header(conn, "authorization"),
         Plug.Conn.get_req_header(conn, "content-type"), body}
      )

      if conn.method == "DELETE" and String.ends_with?(conn.request_path, "/gone"),
        do: conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "not found"}),
        else: Req.Test.json(conn, %{"ok" => true})
    end)

    bearer = ["Bearer ya29.rail"]
    ns = "/api/v1/namespaces/rail"

    assert {:ok, %{"ok" => true}} = Kube.version()
    assert_received {"GET", "/version", "", ^bearer, [], ""}

    assert {:ok, _nodes} = Kube.list_nodes("pool=rail,kubernetes.io/arch=arm64")
    assert_received {"GET", "/api/v1/nodes", "labelSelector=pool%3Drail%2Ckubernetes.io%2Farch%3Darm64", ^bearer, [], ""}

    assert {:ok, _claim} = Kube.create_pvc("rail", %{"kind" => "PersistentVolumeClaim"})
    assert_received {"POST", "/api/v1/namespaces/rail/persistentvolumeclaims", "", ^bearer, ["application/json"], _body}

    assert {:error, {:kube_api_error, 404, %{"message" => "not found"}}} = Kube.delete_pvc("rail", "gone")
    assert {:ok, _pod} = Kube.create_pod("rail", %{"kind" => "Pod"})
    assert {:ok, _pod} = Kube.get_pod("rail", "p")
    assert {:ok, _pods} = Kube.list_pods("rail", "railai.dev/sandbox")
    assert {:ok, _deleting} = Kube.delete_pod("rail", "p", 10)
    path = ns <> "/pods/p"
    assert_received {"DELETE", ^path, "", ^bearer, ["application/json"], body}
    assert %{"kind" => "DeleteOptions", "gracePeriodSeconds" => 10} = Jason.decode!(body)

    assert {:ok, _pod} = Kube.add_ephemeral_container("rail", "p", %{"name" => "browser"})
    path = ns <> "/pods/p/ephemeralcontainers"
    assert_received {"PATCH", ^path, "", ^bearer, ["application/strategic-merge-patch+json"], body}
    assert Jason.decode!(body) == %{"spec" => %{"ephemeralContainers" => [%{"name" => "browser"}]}}

    Req.Test.stub(Kube, &Req.Test.transport_error(&1, :econnrefused))
    assert {:error, %Req.TransportError{reason: :econnrefused}} = Kube.version()
  end

  test "with no Google token, nothing is asked of the cluster" do
    stub(Goth, :fetch, fn _name -> flunk("Goth is off") end)
    stub(Rail, :goth_enabled?, fn -> false end)
    assert {:error, :goth_disabled} = Kube.version()

    stub(Rail, :goth_enabled?, fn -> true end)
    stub(Goth, :fetch, fn Rail.Goth -> {:error, :no_credentials} end)
    assert {:error, {:goth_unavailable, :no_credentials}} = Kube.version()

    stub(Goth, :fetch, fn Rail.Goth -> exit(:timeout) end)
    assert {:error, {:goth_unavailable, :timeout}} = Kube.version()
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
