defmodule Rail.Tools.DevtoolsBridge do
  @moduledoc """
  A loopback port on Rail's side for one sandbox's browser, which listens on the sandbox's own loopback where nothing
  of Rail's can reach it. Each connection to the port is carried over a `devtools` channel of the sandbox's socket to
  the browser's port, so `Rail.Tools.Browser` drives a sandbox's browser as it drives one beside Rail.
  """
  use GenServer, restart: :temporary

  alias Rail.Tools.BridgeRegistry
  alias Rail.Tools.RunnerSocket

  @doc """
  The port bridging to sandbox `sandbox_id`'s browser on `browser_port`, started the first time it is asked for.
  Returns `{:ok, port}`.
  """
  def ensure(sandbox_id, browser_port) do
    case Registry.lookup(BridgeRegistry, sandbox_id) do
      [{pid, _value}] -> GenServer.call(pid, :port)
      [] -> start(sandbox_id, browser_port)
    end
  end

  @doc "Stops sandbox `sandbox_id`'s bridge, if it has one: its sandbox is gone, and its browser with it."
  def stop(sandbox_id) do
    case Registry.lookup(BridgeRegistry, sandbox_id) do
      [{pid, _value}] -> stopped(pid)
      [] -> :ok
    end
  end

  def start_link({sandbox_id, browser_port}) do
    GenServer.start_link(__MODULE__, {sandbox_id, browser_port}, name: {:via, Registry, {BridgeRegistry, sandbox_id}})
  end

  @impl true
  def init({sandbox_id, browser_port}) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    bridge = self()
    callers = [bridge | Process.get(:"$callers", [])]
    acceptor = spawn_link(fn -> accept(listen, sandbox_id, browser_port, bridge, callers) end)
    {:ok, %{listen: listen, port: port, acceptor: acceptor}}
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, {:ok, state.port}, state}

  @impl true
  def terminate(_reason, state) do
    :gen_tcp.close(state.listen)
    :ok
  end

  defp start(sandbox_id, browser_port) do
    case DynamicSupervisor.start_child(Rail.Tools.BridgeSupervisor, {__MODULE__, {sandbox_id, browser_port}}) do
      {:ok, pid} -> GenServer.call(pid, :port)
      # coveralls-ignore-next-line (two asking for the same sandbox's bridge at once)
      {:error, {:already_started, pid}} -> GenServer.call(pid, :port)
    end
  end

  defp accept(listen, sandbox_id, browser_port, bridge, callers) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        handler =
          spawn(fn ->
            Process.put(:"$callers", callers)

            receive do
              :go -> connect(socket, sandbox_id, browser_port)
            end
          end)

        # A connection its client closed already is gone either way.
        case :gen_tcp.controlling_process(socket, handler) do
          :ok -> send(handler, :go)
          # coveralls-ignore-next-line (a client that closed before its socket was handed over)
          {:error, _closed} -> Process.exit(handler, :kill)
        end

        accept(listen, sandbox_id, browser_port, bridge, callers)

      {:error, :closed} ->
        :ok
    end
  end

  # One connection: its bytes go out on a channel of their own, and the browser's come back on it.
  defp connect(socket, sandbox_id, browser_port) do
    case RunnerSocket.open_devtools(sandbox_id, self(), browser_port) do
      {:ok, conn, ch} ->
        case :inet.setopts(socket, active: :once) do
          :ok -> relay(socket, conn, ch)
          # coveralls-ignore-next-line (a client that closed between two reads)
          {:error, _closed} -> RunnerSocket.devtools_close(conn, ch)
        end

      {:error, _not_running} ->
        :gen_tcp.close(socket)
    end
  end

  defp relay(socket, conn, ch) do
    receive do
      {:tcp, ^socket, bytes} ->
        RunnerSocket.devtools_send(conn, ch, bytes)

        case :inet.setopts(socket, active: :once) do
          :ok -> relay(socket, conn, ch)
          # coveralls-ignore-next-line (a client that closed between two reads)
          {:error, _closed} -> RunnerSocket.devtools_close(conn, ch)
        end

      {:tcp_closed, ^socket} ->
        RunnerSocket.devtools_close(conn, ch)

      {:devtools_data, ^ch, bytes} ->
        case :gen_tcp.send(socket, bytes) do
          :ok -> relay(socket, conn, ch)
          # coveralls-ignore-next-line (a client that closed between two reads)
          {:error, _closed} -> RunnerSocket.devtools_close(conn, ch)
        end

      {:devtools_closed, ^ch} ->
        :gen_tcp.close(socket)
    end
  end

  # The registry lets a stopped bridge go a moment after it has gone.
  defp stopped(pid) do
    GenServer.stop(pid, :normal)
  catch
    # coveralls-ignore-next-line (a bridge that went between the lookup and the stop)
    :exit, _gone -> :ok
  end
end
