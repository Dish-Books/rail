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
    {:ok, addresses} = Agent.start_link(fn -> [["127.0.0.1", "192.0.2.1"], ["127.0.0.1", "0.0.0.0"]] end)

    stub(Rail, :sandbox_listen_addresses, fn ->
      Agent.get_and_update(addresses, fn
        [last] -> {last, [last]}
        [now | rest] -> {now, rest}
      end)
    end)

    listener = start_supervised!(RailWeb.SandboxListener)
    assert :sys.get_state(listener) == nil

    send(listener, :listen)
    [loopback, every] = servers = :sys.get_state(listener)
    {:ok, {{127, 0, 0, 1}, _port}} = ThousandIsland.listener_info(loopback)
    {:ok, {{0, 0, 0, 0}, port}} = ThousandIsland.listener_info(every)

    assert {:ok, %{status: 404}} = Req.get("http://127.0.0.1:#{port}/issues", adapter: Req.Finch, retry: false)

    send(listener, :listen)
    assert :sys.get_state(listener) == servers

    send(listener, {:EXIT, self(), :normal})
    assert :sys.get_state(listener) == servers
    ref = Process.monitor(listener)
    Process.exit(loopback, :kill)
    assert_receive {:DOWN, ^ref, :process, ^listener, :killed}
  end
end
