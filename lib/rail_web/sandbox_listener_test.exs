defmodule RailWeb.SandboxListenerTest do
  use Rail.DataCase, async: false

  alias Rail.Tools

  setup :set_mimic_global

  test "listens on the sandbox network's gateway once the network is there, and tries again until it is" do
    test_pid = self()
    assert Rail.sandbox_listen_port() == 4001
    assert Rail.sandbox_listen_addresses() == []
    stub(Rail, :sandbox_runtime, fn -> :docker end)
    stub(Rail, :sandbox_network, fn -> %{name: "rail-sandboxes", subnet: "127.0.0.0/8", gateway: "127.0.0.1"} end)
    stub(Rail, :sandbox_listen_port, fn -> 0 end)
    {:ok, answers} = Agent.start_link(fn -> [{:error, :docker_down}, :ok] end)

    stub(Tools, :ensure_sandbox_network, fn ->
      send(test_pid, :asked)
      Agent.get_and_update(answers, fn [now | rest] -> {now, rest} end)
    end)

    listener = start_supervised!(RailWeb.SandboxListener)
    assert_receive :asked
    assert :sys.get_state(listener) == nil

    send(listener, :listen)
    assert_receive :asked
    [server] = servers = :sys.get_state(listener)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    assert {:ok, %{status: 404}} = Req.get("http://127.0.0.1:#{port}/issues", adapter: Req.Finch, retry: false)

    # Asked again once listening, it keeps the listeners it has.
    send(listener, :listen)
    assert :sys.get_state(listener) == servers
  end

  test "listens on each address a k8s host's pods dial as well, or on none until every one can" do
    stub(Rail, :sandbox_runtime, fn -> :docker end)
    stub(Rail, :sandbox_network, fn -> %{name: "rail-sandboxes", subnet: "127.0.0.0/8", gateway: "127.0.0.1"} end)
    stub(Rail, :sandbox_listen_port, fn -> 0 end)
    stub(Tools, :ensure_sandbox_network, fn -> :ok end)
    {:ok, addresses} = Agent.start_link(fn -> [["192.0.2.1"], ["::1"]] end)
    # The last answer stands, for the listener started again at the end.
    stub(Rail, :sandbox_listen_addresses, fn ->
      Agent.get_and_update(addresses, fn
        [last] -> {last, [last]}
        [now | rest] -> {now, rest}
      end)
    end)

    # An address the machine does not have takes the gateway's listener down with it.
    listener = start_supervised!(RailWeb.SandboxListener)
    assert :sys.get_state(listener) == nil

    send(listener, :listen)
    [gateway, private] = :sys.get_state(listener)
    {:ok, {{127, 0, 0, 1}, _port}} = ThousandIsland.listener_info(gateway)
    {:ok, {{0, 0, 0, 0, 0, 0, 0, 1}, port}} = ThousandIsland.listener_info(private)

    assert {:ok, %{status: 404}} = Req.get("http://[::1]:#{port}/issues", adapter: Req.Finch, retry: false)

    # A listener that goes down takes the rest with it, to be started again; any other exit is no one's.
    send(listener, {:EXIT, self(), :normal})
    assert :sys.get_state(listener) == [gateway, private]
    ref = Process.monitor(listener)
    Process.exit(gateway, :kill)
    assert_receive {:DOWN, ^ref, :process, ^listener, :killed}
  end

  test "with no Docker, as in Rail's own pod, it listens on its addresses alone and asks nothing of Docker" do
    reject(Tools, :ensure_sandbox_network, 0)
    stub(Rail, :sandbox_listen_port, fn -> 0 end)
    stub(Rail, :sandbox_listen_addresses, fn -> ["127.0.0.1"] end)

    listener = start_supervised!(RailWeb.SandboxListener)
    [server] = :sys.get_state(listener)
    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    assert {:ok, %{status: 404}} = Req.get("http://127.0.0.1:#{port}/issues", adapter: Req.Finch, retry: false)
  end
end
