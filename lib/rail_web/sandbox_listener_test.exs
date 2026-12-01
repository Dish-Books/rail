defmodule RailWeb.SandboxListenerTest do
  use Rail.DataCase, async: false

  setup :set_mimic_global

  test "with no address to listen on, as in the suite, it holds no listener" do
    assert Rail.sandbox_listen_port() == 4001
    assert Rail.sandbox_listen_addresses() == []

    listener = start_supervised!(RailWeb.SandboxListener)
    assert :sys.get_state(listener) == []
  end

  test "listens on each address its pods dial, or on none until every one can, trying again" do
    stub(Rail, :sandbox_listen_port, fn -> 0 end)
    {:ok, addresses} = Agent.start_link(fn -> [["127.0.0.1", "192.0.2.1"], ["127.0.0.1", "::1"]] end)
    # The last answer stands, for the listener started again at the end.
    stub(Rail, :sandbox_listen_addresses, fn ->
      Agent.get_and_update(addresses, fn
        [last] -> {last, [last]}
        [now | rest] -> {now, rest}
      end)
    end)

    # An address the machine does not have takes the listener before it down with it.
    listener = start_supervised!(RailWeb.SandboxListener)
    assert :sys.get_state(listener) == nil

    send(listener, :listen)
    [ipv4, ipv6] = servers = :sys.get_state(listener)
    {:ok, {{127, 0, 0, 1}, _port}} = ThousandIsland.listener_info(ipv4)
    {:ok, {{0, 0, 0, 0, 0, 0, 0, 1}, port}} = ThousandIsland.listener_info(ipv6)

    # It serves the sandbox socket and nothing else of Rail.
    assert {:ok, %{status: 404}} = Req.get("http://[::1]:#{port}/issues", adapter: Req.Finch, retry: false)

    # Asked again once listening, it keeps the listeners it has.
    send(listener, :listen)
    assert :sys.get_state(listener) == servers

    # A listener that goes down takes the rest with it, to be started again; any other exit is no one's.
    send(listener, {:EXIT, self(), :normal})
    assert :sys.get_state(listener) == servers
    ref = Process.monitor(listener)
    Process.exit(ipv4, :kill)
    assert_receive {:DOWN, ^ref, :process, ^listener, :killed}
  end
end
