defmodule RailTest do
  use ExUnit.Case, async: false

  setup do
    saved = for key <- [:k8s, :sandbox, :browser], into: %{}, do: {key, Application.fetch_env(:rail, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:rail, key, value)
          :error -> Application.delete_env(:rail, key)
        end
      end
    end)
  end

  test "the sandbox socket's Access check needs the team's domain and the socket app's tag" do
    config = Application.get_env(:rail, :cloudflare_access, [])
    on_exit(fn -> Application.put_env(:rail, :cloudflare_access, config) end)

    Application.put_env(
      :rail,
      :cloudflare_access,
      Keyword.merge(config, team_domain: "team.cloudflareaccess.com", sandbox_aud: "tag")
    )

    assert Rail.sandbox_access() == %{team_domain: "team.cloudflareaccess.com", aud: "tag"}

    Application.put_env(:rail, :cloudflare_access, Keyword.merge(config, team_domain: nil, sandbox_aud: "tag"))
    assert Rail.sandbox_access() == nil
  end

  test "a sandbox's pod runs in the rail-sandboxes namespace, from the image's /workspace checkout, unless configured" do
    Application.delete_env(:rail, :k8s)

    assert Rail.k8s() == %{
             namespace: "rail-sandboxes",
             storage_class: nil,
             disk_gb: 20,
             node_selector: %{},
             tolerations: [],
             browser_image: "chromedp/headless-shell:latest",
             browser_command: "/headless-shell/headless-shell",
             seed_checkout: "/workspace",
             shm_size_gb: 2
           }
  end

  test "the cluster's settings are what Rail is configured with" do
    toleration = %{"key" => "sandbox", "operator" => "Exists", "effect" => "NoSchedule"}

    Application.put_env(:rail, :k8s,
      namespace: "agents",
      storage_class: "premium-rwo",
      disk_gb: 50,
      node_selector: %{"pool" => "sandboxes"},
      tolerations: [toleration],
      browser_image: "chrome:1",
      browser_command: "/opt/chrome/chrome",
      seed_checkout: "/src",
      shm_size_gb: 4
    )

    assert Rail.k8s() == %{
             namespace: "agents",
             storage_class: "premium-rwo",
             disk_gb: 50,
             node_selector: %{"pool" => "sandboxes"},
             tolerations: [toleration],
             browser_image: "chrome:1",
             browser_command: "/opt/chrome/chrome",
             seed_checkout: "/src",
             shm_size_gb: 4
           }
  end

  test "a sandbox dials the socket's own listener on 4001, which serves no other address, unless configured" do
    Application.delete_env(:rail, :sandbox)

    assert Rail.sandbox_url() == "ws://localhost:4001/sandbox/socket"
    assert Rail.sandbox_listen_port() == 4001
    assert Rail.sandbox_listen_addresses() == []
    assert Rail.private_networks() == []
  end

  test "a pod has three minutes to come up, and an idle one is stopped after two, unless configured" do
    Application.delete_env(:rail, :sandbox)

    assert Rail.k8s_ready_ms() == 180_000
    assert Rail.pass_ready_ms() == 180_000
    assert Rail.sandbox_idle_seconds() == 30
  end

  test "the sandbox settings are what Rail is configured with" do
    Application.put_env(:rail, :sandbox,
      url: "ws://rail-socket.rail:4001/sandbox/socket",
      listen_port: 4101,
      listen_addresses: ["0.0.0.0"],
      private_networks: ["10.0.0.0/8"],
      k8s_ready_ms: 1_000,
      pass_ready_ms: 2_000,
      idle_seconds: 5
    )

    assert Rail.sandbox_url() == "ws://rail-socket.rail:4001/sandbox/socket"
    assert Rail.sandbox_listen_port() == 4101
    assert Rail.sandbox_listen_addresses() == ["0.0.0.0"]
    assert Rail.private_networks() == ["10.0.0.0/8"]
    assert Rail.k8s_ready_ms() == 1_000
    assert Rail.pass_ready_ms() == 2_000
    assert Rail.sandbox_idle_seconds() == 5
  end

  test "a task holds six browsers at once, and waits ten minutes for one, unless configured" do
    Application.delete_env(:rail, :browser)

    assert Rail.browser_max_per_task() == 6
    assert Rail.browser_slot_wait_ms() == to_timeout(minute: 10)

    Application.put_env(:rail, :browser, max_per_task: 2, slot_wait_ms: 50)

    assert Rail.browser_max_per_task() == 2
    assert Rail.browser_slot_wait_ms() == 50
  end
end
