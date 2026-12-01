defmodule Rail.Tools.Clients.KubeTest do
  use Rail.DataCase, async: true

  alias Rail.Tools.Clients.Kube

  @kubeconfig Path.expand("../../../../test/fixtures/kube/kubeconfig.yaml", __DIR__)
  @fixtures Path.dirname(@kubeconfig)

  test "each call goes to its path as the kubeconfig's user, and the API's own errors come back as it said them" do
    test_pid = self()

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

    bearer = ["Bearer fake-token"]
    ns = "/api/v1/namespaces/rail"

    assert {:ok, %{"ok" => true}} = Kube.version(nil)
    assert_received {"GET", "/version", "", ^bearer, [], ""}

    assert {:ok, _nodes} = Kube.list_nodes(nil, "pool=rail")
    assert_received {"GET", "/api/v1/nodes", "labelSelector=pool%3Drail", ^bearer, [], ""}

    assert {:ok, _claim} = Kube.create_pvc(nil, "rail", %{"kind" => "PersistentVolumeClaim"})
    assert_received {"POST", "/api/v1/namespaces/rail/persistentvolumeclaims", "", ^bearer, ["application/json"], _body}

    assert {:error, {:kube_api_error, 404, %{"message" => "not found"}}} = Kube.delete_pvc(nil, "rail", "gone")
    assert {:ok, _pod} = Kube.create_pod(nil, "rail", %{"kind" => "Pod"})
    assert {:ok, _pod} = Kube.get_pod(nil, "rail", "p")
    assert {:ok, _pods} = Kube.list_pods(nil, "rail", "railai.dev/sandbox")
    assert {:ok, _deleting} = Kube.delete_pod(nil, "rail", "p", 10)
    path = ns <> "/pods/p"
    assert_received {"DELETE", ^path, "", ^bearer, ["application/json"], body}
    assert %{"kind" => "DeleteOptions", "gracePeriodSeconds" => 10} = Jason.decode!(body)

    assert {:ok, _pod} = Kube.add_ephemeral_container(nil, "rail", "p", %{"name" => "browser"})
    path = ns <> "/pods/p/ephemeralcontainers"
    assert_received {"PATCH", ^path, "", ^bearer, ["application/strategic-merge-patch+json"], body}
    assert Jason.decode!(body) == %{"spec" => %{"ephemeralContainers" => [%{"name" => "browser"}]}}

    Req.Test.stub(Kube, &Req.Test.transport_error(&1, :econnrefused))
    assert {:error, %Req.TransportError{reason: :econnrefused}} = Kube.version(nil)

    # A user with no way in asks nothing of the cluster.
    assert {:error, {:kubeconfig, "the user has no token or client certificate"}} = Kube.version("no-credentials")
  end

  test "a kubeconfig's context names the server, the CA it trusts and the user Rail is" do
    config = [kubeconfig: @kubeconfig]
    [ca] = for {:Certificate, der, _info} <- :public_key.pem_decode(File.read!(Path.join(@fixtures, "ca.crt"))), do: der

    assert {:ok, %{server: "https://kube.test:6443", auth: {:bearer, "fake-token"}, tls: tls}} = Kube.cluster(nil, config)
    assert tls[:verify] == :verify_peer and tls[:cacerts] == [ca]

    assert {:ok, %{auth: {:bearer, "fake-file-token"}, tls: tls}} = Kube.cluster("token-file", config)
    assert tls[:cacerts] == [ca]

    assert {:ok, %{tls: tls}} = Kube.cluster("system-ca", config)
    assert tls[:cacerts] != [] and tls[:cacerts] != [ca]

    # A client certificate, as files beside the kubeconfig or inline, with a key made for this test alone.
    %{cert: cert, key: key} = :public_key.pkix_test_root_cert(~c"rail-test", [])
    cert_pem = :public_key.pem_encode([{:Certificate, cert, :not_encrypted}])
    key_pem = :public_key.pem_encode([:public_key.pem_entry_encode(elem(key, 0), key)])
    dir = Path.join(System.tmp_dir!(), "kubeconfig-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    File.write!(Path.join(dir, "client.crt"), cert_pem)
    File.write!(Path.join(dir, "client.key"), key_pem)

    File.write!(Path.join(dir, "kubeconfig.yaml"), """
    clusters:
      - {name: insecure, cluster: {server: "https://kube.test:6443", insecure-skip-tls-verify: true}}
      - {name: lost-ca, cluster: {server: "https://kube.test:6443", certificate-authority: missing.crt}}
    contexts:
      - {name: cert-files, context: {cluster: insecure, user: cert-files}}
      - {name: cert-data, context: {cluster: insecure, user: cert-data}}
      - {name: not-pem, context: {cluster: insecure, user: not-pem}}
      - {name: lost-ca, context: {cluster: lost-ca, user: cert-files}}
    users:
      - {name: cert-files, user: {client-certificate: client.crt, client-key: client.key}}
      - {name: cert-data, user: {client-certificate-data: #{Base.encode64(cert_pem)}, client-key-data: #{Base.encode64(key_pem)}}}
      - {name: not-pem, user: {client-certificate-data: #{Base.encode64("nope")}, client-key-data: #{Base.encode64("nope")}}}
    """)

    config = [kubeconfig: Path.join(dir, "kubeconfig.yaml")]

    key_type = elem(key, 0)

    for context <- ["cert-files", "cert-data"] do
      assert {:ok, %{auth: nil, tls: tls}} = Kube.cluster(context, config)
      assert tls[:verify] == :verify_none and tls[:cert] == cert
      assert {^key_type, _der} = tls[:key]
    end

    assert {:error, {:kubeconfig, "the user's client certificate or key is not PEM"}} = Kube.cluster("not-pem", config)
    assert {:error, :enoent} = Kube.cluster("lost-ca", config)
  end

  test "a kubeconfig Rail can't use says why" do
    config = [kubeconfig: @kubeconfig]

    assert {:error, {:kubeconfig, "an exec plugin is not run; give Rail's user a service account token"}} =
             Kube.cluster("exec", config)

    assert {:error, {:kubeconfig, "client-certificate-data is not base64"}} = Kube.cluster("bad-cert-data", config)
    assert {:error, {:kubeconfig, "certificate-authority-data is not base64"}} = Kube.cluster("bad-ca", config)
    assert {:error, {:kubeconfig, "no user \"missing\""}} = Kube.cluster("no-user", config)
    assert {:error, {:kubeconfig, "no context \"elsewhere\""}} = Kube.cluster("elsewhere", config)

    missing = Path.join(@fixtures, "missing.yaml")
    assert {:error, {:kubeconfig, why}} = Kube.cluster(nil, kubeconfig: missing)
    assert String.starts_with?(why, missing <> ": ")

    not_one = Path.join(System.tmp_dir!(), "kubeconfig-#{System.unique_integer([:positive])}.yaml")
    File.write!(not_one, "just a line\n")
    on_exit(fn -> File.rm(not_one) end)
    why = not_one <> " is not a kubeconfig"
    assert {:error, {:kubeconfig, ^why}} = Kube.cluster(nil, kubeconfig: not_one)
  end

  test "in a cluster, Rail is its pod's service account, at the API's service address" do
    dir = Path.join(System.tmp_dir!(), "kube-sa-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    File.cp!(Path.join(@fixtures, "ca.crt"), Path.join(dir, "ca.crt"))
    File.write!(Path.join(dir, "token"), "sa-token\n")

    assert {:error, :no_cluster} = Kube.cluster(nil, service_host: nil)
    # The suite runs in no cluster, so the environment names none.
    assert {:error, :no_cluster} = Kube.cluster(nil, [])

    assert {:ok,
            %{server: "https://10.0.0.1:443", auth: {:bearer, "sa-token"}, tls: [verify: :verify_peer, cacerts: [_ca]]}} =
             Kube.cluster(nil, service_host: "10.0.0.1", service_port: "443", service_account_dir: dir)

    assert {:ok, %{server: "https://[fd00::1]:6443"}} =
             Kube.cluster(nil, service_host: "fd00::1", service_port: "6443", service_account_dir: dir)

    assert {:error, :enoent} = Kube.cluster(nil, service_host: "10.0.0.1", service_account_dir: Path.join(dir, "none"))
  end
end
