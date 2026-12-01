defmodule Rail.Tools.BrowserTest do
  use ExUnit.Case, async: true

  import Rail.FakeCdp

  alias Rail.Tools.Browser

  setup do
    %{url: url} = fake_cdp()

    %{url: url}
  end

  test "answers a command sent before the upgrade has finished", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url)

    assert {:ok, %{"echo" => %{"url" => "about:blank"}}} =
             Browser.call(connection, "Target.createTarget", %{url: "about:blank"}, 15_000)
  end

  test "puts the method's arguments under params and the session at the top", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url)

    echo = %{"expression" => "1 + 1", "returnByValue" => true}

    assert {:ok, %{"echo" => ^echo, "session" => "sess_1"}} =
             Browser.call(connection, "Runtime.evaluate", %{
               expression: "1 + 1",
               returnByValue: true,
               session: "sess_1"
             })
  end

  test "a command that takes nothing still sends an empty params", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url)

    assert {:ok, %{"echo" => %{}, "session" => nil}} = Browser.call(connection, "Browser.getVersion")
  end

  test "a method whose own arguments include a session id still reaches its tab", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url)

    assert {:ok, %{"echo" => %{"sessionId" => 7}, "session" => "sess_1"}} =
             Browser.call(connection, "Page.screencastFrameAck", %{session: "sess_1", sessionId: 7})
  end

  test "a cast reaches Chrome without anybody waiting for the answer", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url)

    assert :ok = Browser.cast(connection, "Page.screencastFrameAck", %{sessionId: 1})

    assert {:ok, %{"echo" => %{}}} = Browser.call(connection, "Browser.getVersion")
  end

  test "a request returns at once and its answer arrives as a message", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url)

    request = Browser.send_request(connection, "Test.Slow", %{n: 1})

    assert_receive message, 5_000
    assert {:reply, {:ok, %{"echo" => %{"n" => 1}}}} = :gen_server.check_response(message, request)
  end

  test "a url with a query keeps it", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url <> "?foo=1")

    assert {:ok, %{"echo" => %{}}} = Browser.call(connection, "Browser.getVersion")
  end

  test "noise on the wire is ignored rather than answered", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url)

    assert {:ok, %{}} = Browser.call(connection, "Test.Noise")

    send(connection, :tick)

    assert {:ok, %{"echo" => %{}}} = Browser.call(connection, "Browser.getVersion")
  end

  test "the connection ends when the socket does", %{url: url} do
    Process.flag(:trap_exit, true)
    {:ok, connection} = Browser.start_link(url: url)

    assert {:ok, _closing} = Browser.call(connection, "Test.Close")

    assert_receive {:EXIT, ^connection, :normal}, 5_000
  end

  test "a slow command does not hold up the one behind it", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url)

    slow = Task.async(fn -> Browser.call(connection, "Test.Slow", %{n: 1}) end)
    Process.sleep(10)

    assert {:ok, %{"echo" => %{"n" => 2}}} = Browser.call(connection, "Test.Fast", %{n: 2})
    assert {:ok, %{"echo" => %{"n" => 1}}} = Task.await(slow)
  end

  test "a command Chrome refuses comes back as an error", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url)

    assert {:error, "no such target"} = Browser.call(connection, "Test.Error")
  end

  test "what Chrome says unprompted goes to the subscribers", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url, subscribe: self())

    assert {:ok, _result} = Browser.call(connection, "Test.Event")
    assert_receive {:cdp_event, "Page.screencastFrame", %{"data" => "frame"}}
  end

  test "a process can subscribe after the connection is up", %{url: url} do
    {:ok, connection} = Browser.start_link(url: url)

    assert :ok = Browser.subscribe(connection, self())
    assert {:ok, _result} = Browser.call(connection, "Test.Event")
    assert_receive {:cdp_event, "Page.screencastFrame", _params}
  end

  test "a connection to nothing goes down saying why" do
    Process.flag(:trap_exit, true)

    assert {:ok, connection} = Browser.start_link(url: "ws://127.0.0.1:1/devtools/browser/gone")
    reference = Process.monitor(connection)

    assert_receive {:DOWN, ^reference, :process, ^connection, {:cdp_connect_failed, _reason}}, 5_000
  end
end
