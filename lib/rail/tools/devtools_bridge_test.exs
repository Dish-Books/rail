defmodule Rail.Tools.DevtoolsBridgeTest do
  # The test process stands for the sandbox's runner connection, registered under the sandbox's id.
  use Rail.DataCase, async: true

  alias Rail.Tools.DevtoolsBridge
  alias Rail.Tools.RunnerRegistry

  setup do
    sandbox_id = "sbx_bridge_#{System.unique_integer([:positive])}"
    {:ok, _owner} = Registry.register(RunnerRegistry, sandbox_id, nil)
    on_exit(fn -> DevtoolsBridge.stop(sandbox_id) end)
    %{sandbox_id: sandbox_id}
  end

  test "each connection to the bridge is a devtools channel to the sandbox's browser, both ways", %{
    sandbox_id: sandbox_id
  } do
    assert {:ok, port} = DevtoolsBridge.ensure(sandbox_id, 9222)
    assert {:ok, ^port} = DevtoolsBridge.ensure(sandbox_id, 9222)

    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    assert_receive {:open_devtools, from, ref, handler, 9222}
    send(from, {ref, {:ok, self(), 5}})

    :ok = :gen_tcp.send(socket, "GET /json/version")
    assert_receive {:devtools_send, 5, "GET /json/version"}

    send(handler, {:devtools_data, 5, "HTTP/1.1 200 OK"})
    assert {:ok, "HTTP/1.1 200 OK"} = :gen_tcp.recv(socket, 0, 1_000)

    send(handler, {:devtools_closed, 5})
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 1_000)
  end

  test "a connection closed from Rail's side closes its channel, and one with no runner is closed", %{
    sandbox_id: sandbox_id
  } do
    {:ok, port} = DevtoolsBridge.ensure(sandbox_id, 9222)

    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    assert_receive {:open_devtools, from, ref, _handler, 9222}
    send(from, {ref, {:ok, self(), 7}})
    :ok = :gen_tcp.close(socket)
    assert_receive {:devtools_close, 7}

    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    assert_receive {:open_devtools, from, ref, handler, 9222}
    send(from, {ref, {:ok, self(), 9}})
    :ok = :gen_tcp.close(socket)
    send(handler, {:devtools_data, 9, "too late"})
    assert_receive {:devtools_close, 9}

    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    assert_receive {:open_devtools, from, ref, _handler, 9222}
    send(from, {ref, {:error, :not_running}})
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 1_000)

    assert :ok = DevtoolsBridge.stop(sandbox_id)
    assert :ok = DevtoolsBridge.stop(sandbox_id)
  end
end
