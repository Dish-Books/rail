defmodule RailWeb.SandboxListenerTest do
  use Rail.DataCase, async: false

  alias Rail.Tools

  setup :set_mimic_global

  test "listens on the sandbox network's gateway once the network is there, and tries again until it is" do
    test_pid = self()
    assert Rail.sandbox_listen_port() == 4001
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
    server = :sys.get_state(listener)
    assert is_pid(server)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    assert {:ok, %{status: 404}} = Req.get("http://127.0.0.1:#{port}/issues", adapter: Req.Finch, retry: false)

    # Asked again once listening, it keeps the listener it has.
    send(listener, :listen)
    assert :sys.get_state(listener) == server
  end
end
