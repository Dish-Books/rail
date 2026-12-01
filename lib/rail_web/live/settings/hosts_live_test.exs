defmodule RailWeb.Settings.HostsLiveTest do
  use RailWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.SandboxHost
  alias Rail.Users

  setup %{conn: conn} do
    id = System.unique_integer([:positive])

    {:ok, admin} =
      Users.register_oauth_user(%{
        github_id: "hosts_admin_gh_#{id}",
        login: "hosts_admin_#{id}",
        email: "hosts_admin_#{id}@example.com",
        admin: true
      })

    {:ok, regular} =
      Users.register_oauth_user(%{github_id: "hosts_gh_#{id}", login: "hosts_#{id}", email: "hosts_#{id}@example.com"})

    %{admin_conn: log_in_user(conn, admin), regular_conn: log_in_user(conn, regular)}
  end

  test "is admin only", %{regular_conn: conn} do
    assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/settings/hosts")
  end

  test "lists Rail's own host first, then every other host with what it has and how it stands", %{admin_conn: conn} do
    {connected, _token} = mac_host(%{"name" => "b-connected", "platforms" => ["ios", "android"]})

    connected
    |> SandboxHost.connection_changeset(%{
      reported: %{"cpus" => 6, "memory_gb" => 12, "slots" => 1, "version" => "0.2.0"},
      connected_at: DateTime.utc_now(),
      address: "203.0.113.7"
    })
    |> Repo.update!()

    connect_host(connected.id, self())
    {never, _token} = mac_host(%{"name" => "a-never"})
    {dropped, _token} = mac_host(%{"name" => "c-dropped"})

    dropped
    |> SandboxHost.connection_changeset(%{connected_at: DateTime.utc_now(), seen_at: DateTime.utc_now()})
    |> Repo.update!()

    RailTest.FakeKube.start(%{down: true})
    k8s = k8s_host(%{"name" => "d-k8s"})

    {:ok, view, _html} = live(conn, ~p"/settings/hosts")
    render_async(view)

    assert has_element?(view, "#tab-hosts")
    assert has_element?(view, "#hosts-count", "5")
    assert has_element?(view, "#host-row-rail", "Rail's host")
    assert has_element?(view, "#host-row-rail", "Beside Rail, with no sandbox")
    assert has_element?(view, "#host-status-rail", "Ready")
    assert has_element?(view, "#host-cpus-rail", "of 4")
    assert has_element?(view, "#host-image-rail", "rail-sandbox:latest")
    assert has_element?(view, "#host-platforms-rail", "Web")

    assert has_element?(view, "#host-status-#{connected.id}", "Connected")
    assert has_element?(view, "#host-status-#{connected.id}", "0 of 1 running")
    assert has_element?(view, "#host-cpus-#{connected.id}", "of 6")
    assert has_element?(view, "#host-memory-#{connected.id}", "12 GB")
    assert has_element?(view, "#host-platforms-#{connected.id}", "iOS")
    refute has_element?(view, "#host-platforms-#{connected.id}", "Web")
    assert has_element?(view, "#host-status-#{never.id}", "Never connected")
    assert has_element?(view, "#host-cpus-#{never.id}", "—")
    assert has_element?(view, "#host-memory-#{never.id}", "—")
    assert has_element?(view, "#host-status-#{dropped.id}", "Disconnected")
    assert has_element?(view, "#host-status-#{dropped.id}", "last seen")
    assert has_element?(view, "#host-status-#{k8s.id}", "Never reached")
    assert has_element?(view, "#host-status-#{k8s.id}", "503: the cluster is down")
    assert has_element?(view, "#host-image-#{k8s.id}", "registry.test/rail/rail-sandbox:1")

    view |> element("#host-row-#{connected.id}") |> render_click()
    assert has_element?(view, "#host-sheet-version", "0.2.0")
    assert has_element?(view, "#host-sheet-address", "203.0.113.7")
    assert has_element?(view, "#host-sheet-slots", "0 of 1 running")
    refute has_element?(view, "#host-sheet-token")
  end

  test "adds a k8s host, which needs no token, and shows what its cluster answers", %{admin_conn: conn} do
    kube = RailTest.FakeKube.start(%{nodes: [RailTest.FakeKube.node("pool-1", "8", "32Gi")]})
    {:ok, view, _html} = live(conn, ~p"/settings/hosts")
    render_async(view)

    view |> element("#add-host-button") |> render_click()
    view |> element("#add-host-form") |> render_change(%{"sandbox_host" => %{"engine" => "k8s", "name" => "gke"}})
    assert has_element?(view, "#host-engine-k8s-note")
    assert has_element?(view, "#host-k8s-input")
    assert has_element?(view, "#host-platform-web")
    refute has_element?(view, "#host-platform-ios")
    refute has_element?(view, "#host-connection-input")
    assert has_element?(view, "#add-host-setup-link[href$='k8s-host.md']")

    view
    |> element("#add-host-form")
    |> render_change(%{
      "sandbox_host" => %{"engine" => "k8s", "name" => "gke", "k8s" => %{"disk_gb" => "0", "namespace" => "Rail"}}
    })

    assert has_element?(view, "#host-k8s-disk_gb-input-error", "must be greater than 0")
    assert has_element?(view, "#host-k8s-namespace-input-error", "lowercase")
    assert has_element?(view, "#host-k8s-image-input-error", "can't be blank")

    view
    |> element("#add-host-form")
    |> render_submit(%{
      "sandbox_host" => %{
        "engine" => "k8s",
        "name" => "gke",
        "platforms" => ["", "web"],
        "connection" => "private",
        "k8s" => %{
          "namespace" => "rail-sandboxes",
          "node_selector" => "cloud.google.com/gke-nodepool=rail-sandboxes",
          "taint" => "railai.dev/sandboxes=true:NoSchedule",
          "image" => "registry.test/rail/rail-sandbox:1",
          "runner_image" => "registry.test/rail/rail-runner:1",
          "sandbox_url" => "ws://10.128.0.2:4001/sandbox/socket",
          "disk_gb" => "40",
          "scratch_gb" => "5"
        }
      }
    })

    assert %SandboxHost{id: id, engine: :k8s, token_hash: nil, k8s: %{disk_gb: 40, namespace: "rail-sandboxes"}} =
             Repo.get_by!(SandboxHost, name: "gke")

    assert has_element?(view, "#host-sheet")
    refute has_element?(view, "#host-sheet-token")
    refute has_element?(view, "#new-token-button")
    assert has_element?(view, "#host-sheet-nodes", "1")
    assert has_element?(view, "#host-sheet-version", "v1.33.4-gke.1")
    assert has_element?(view, "#host-sheet", "Kubernetes")
    assert has_element?(view, "#host-status-#{id}", "Answering")
    assert has_element?(view, "#host-cpus-#{id}", "of 8")
    assert has_element?(view, "#host-memory-#{id}", "32 GB")
    assert has_element?(view, "#host-sheet-setup-link[href$='k8s-host.md']")

    # Its form edits its cluster's settings, and it never has a token to make.
    view
    |> element("#edit-host-form")
    |> render_submit(%{"sandbox_host" => %{"k8s" => %{"image" => "registry.test/rail/rail-sandbox:2"}}})

    assert %SandboxHost{k8s: %{image: "registry.test/rail/rail-sandbox:2", disk_gb: 40}} = Repo.get!(SandboxHost, id)

    render_click(view, "confirm_token", %{})
    render_click(view, "token", %{})
    assert has_element?(view, "#hosts-error-text", "A k8s host has no control token")

    # Once its cluster stops answering, it says since when, and why.
    RailTest.FakeKube.update(kube, &%{&1 | down: true})
    stale = Repo.get!(SandboxHost, id)

    Repo.update!(
      SandboxHost.connection_changeset(stale, %{
        seen_at: ~U[2026-11-30 12:00:00Z],
        reported: Map.delete(stale.reported, "checked_at")
      })
    )

    send(view.pid, {:sandbox_host_changed, id})
    render_async(view)
    assert has_element?(view, "#host-status-#{id}", "Unreachable")
    assert has_element?(view, "#host-status-#{id}", "last seen")
  end

  test "Rail's own host says when it cannot be read", %{admin_conn: conn} do
    stub(Rail, :sandbox_runtime, fn -> :docker end)
    stub(Tools, :get_sandbox_capacity, fn -> {:error, :econnrefused} end)

    {:ok, view, _html} = live(conn, ~p"/settings/hosts")
    render_async(view)

    assert has_element?(view, "#host-row-rail", "Docker, run by Rail")
    assert has_element?(view, "#host-status-rail", "Unreachable")
    assert has_element?(view, "#host-status-rail", "econnrefused")
  end

  test "adds a Mac, which shows its control token once", %{admin_conn: conn} do
    {mac_with_name, _token} = mac_host(%{"name" => "taken"})
    {:ok, view, _html} = live(conn, ~p"/settings/hosts")
    render_async(view)

    view |> element("#add-host-button") |> render_click()
    assert has_element?(view, "#add-host-sheet")
    assert has_element?(view, "#host-platform-web[checked]")
    assert has_element?(view, "#host-access-client-id-input")

    view
    |> element("#add-host-form")
    |> render_change(%{"sandbox_host" => %{"name" => "", "connection" => "private", "platforms" => [""]}})

    assert has_element?(view, "#host-platforms-error", "pick at least one")
    refute has_element?(view, "#host-access-client-id-input")

    view
    |> element("#add-host-form")
    |> render_submit(%{"sandbox_host" => %{"engine" => "mac", "name" => mac_with_name.name, "platforms" => ["", "ios"]}})

    assert has_element?(view, "#add-host-form", "has already been taken")

    view
    |> element("#add-host-form")
    |> render_submit(%{
      "sandbox_host" => %{
        "engine" => "mac",
        "name" => "dishbooks-mac-mini",
        "platforms" => ["", "ios", "android"],
        "connection" => "access",
        "access_client_id" => "dishbooks-mac-mini.access"
      }
    })

    assert %SandboxHost{id: id, platforms: [:ios, :android], access_client_id: "dishbooks-mac-mini.access"} =
             Repo.get_by!(SandboxHost, name: "dishbooks-mac-mini")

    assert has_element?(view, "#host-sheet")
    assert has_element?(view, "#host-row-#{id}[aria-selected=true]")

    token =
      view |> element("#host-sheet-token-value") |> render() |> Floki.parse_fragment!() |> Floki.text() |> String.trim()

    assert Repo.get!(SandboxHost, id).token_hash == :crypto.hash(:sha256, token)

    # Opening the host again does not show it.
    view |> element("#host-sheet-close") |> render_click()
    view |> element("#host-row-#{id}") |> render_click()
    refute has_element?(view, "#host-sheet-token")
  end

  test "edits a host, makes it a new token and removes it, each after asking", %{admin_conn: conn} do
    {host, old} = mac_host(%{"name" => "dishbooks-mac-mini"})
    {:ok, view, _html} = live(conn, ~p"/settings/hosts")
    render_async(view)

    view |> element("#host-row-#{host.id}") |> render_click()
    view |> element("#edit-host-form") |> render_change(%{"sandbox_host" => %{"name" => ""}})
    assert has_element?(view, "#edit-host-form", "can't be blank")
    view |> element("#edit-host-form") |> render_submit(%{"sandbox_host" => %{"name" => ""}})
    assert has_element?(view, "#edit-host-form", "can't be blank")

    view
    |> element("#edit-host-form")
    |> render_submit(%{"sandbox_host" => %{"name" => "dishbooks-mac-mini", "platforms" => ["", "android"]}})

    assert %SandboxHost{platforms: [:android]} = Repo.reload!(host)
    assert has_element?(view, "#host-platforms-#{host.id}", "Android")

    # Escape with a modal open closes only the modal.
    view |> element("#new-token-button") |> render_click()
    assert has_element?(view, "#host-modal-title", "New token for dishbooks-mac-mini")
    render_keydown(view, "close_sheet", %{"key" => "Escape"})
    refute has_element?(view, "#host-modal")
    assert has_element?(view, "#host-sheet")

    view |> element("#new-token-button") |> render_click()
    view |> element("#cancel-host-modal-button") |> render_click()
    refute has_element?(view, "#host-modal")
    assert Repo.reload!(host).token_hash == :crypto.hash(:sha256, old)

    view |> element("#new-token-button") |> render_click()
    view |> element("#confirm-host-modal-button") |> render_click()
    assert has_element?(view, "#host-sheet-token")
    refute Repo.reload!(host).token_hash == :crypto.hash(:sha256, old)

    view |> element("#remove-host-button") |> render_click()
    assert has_element?(view, "#host-modal-body", "starts nothing more there")
    view |> element("#confirm-host-modal-button") |> render_click()
    refute has_element?(view, "#host-sheet")
    refute has_element?(view, "#host-row-#{host.id}")
    assert %SandboxHost{removed_at: %DateTime{}} = Repo.reload!(host)

    # A confirm that lands after its modal closed does nothing.
    assert render_click(view, "remove", %{}) =~ "Hosts"
    assert render_click(view, "open_host", %{"host_id" => "hst_gone"}) =~ "Hosts"
  end

  test "follows hosts as they connect and drop, without a reload", %{admin_conn: conn} do
    {host, _token} = mac_host(%{"name" => "dishbooks-mac-mini"})
    {:ok, view, _html} = live(conn, ~p"/settings/hosts")
    render_async(view)
    assert has_element?(view, "#host-status-#{host.id}", "Never connected")

    host |> SandboxHost.connection_changeset(%{connected_at: DateTime.utc_now()}) |> Repo.update!()
    connect_host(host.id, self())
    send(view.pid, {:sandbox_host_changed, host.id})
    render_async(view)
    assert has_element?(view, "#host-status-#{host.id}", "Connected")

    send(view.pid, :sandboxes_changed)
    render_async(view)
    assert has_element?(view, "#host-status-#{host.id}", "0 running")
  end

  test "says so when a change is refused, until it is put away", %{admin_conn: conn} do
    {host, _token} = mac_host(%{"name" => "dishbooks-mac-mini"})
    stub(Tools, :reset_sandbox_host_token, fn _scope, _host -> {:error, :not_authorized} end)
    stub(Tools, :remove_sandbox_host, fn _scope, _host -> {:error, :not_authorized} end)
    stub(Tools, :update_sandbox_host, fn _scope, _host, _attrs -> {:error, :not_authorized} end)
    stub(Tools, :create_sandbox_host, fn _scope, _attrs -> {:error, :not_authorized} end)

    {:ok, view, _html} = live(conn, ~p"/settings/hosts")
    render_async(view)
    view |> element("#host-row-#{host.id}") |> render_click()

    view |> element("#new-token-button") |> render_click()
    view |> element("#confirm-host-modal-button") |> render_click()
    assert has_element?(view, "#hosts-error-text", "Only admins can change hosts.")
    view |> element("#clear-hosts-error-button") |> render_click()
    refute has_element?(view, "#hosts-error-banner")

    view |> element("#remove-host-button") |> render_click()
    view |> element("#confirm-host-modal-button") |> render_click()
    assert has_element?(view, "#hosts-error-banner")

    view |> element("#edit-host-form") |> render_submit(%{"sandbox_host" => %{"name" => "x"}})
    view |> element("#add-host-button") |> render_click()
    view |> element("#add-host-form") |> render_change(%{"sandbox_host" => %{"engine" => "mac", "name" => "y"}})
    view |> element("#add-host-form") |> render_submit(%{"sandbox_host" => %{"engine" => "mac", "name" => "y"}})
    assert has_element?(view, "#hosts-error-banner")
  end
end
