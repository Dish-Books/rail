defmodule RailWeb.SandboxListener do
  @moduledoc """
  Where a sandbox's runner dials Rail: a listener of its own that serves `/sandbox/socket` and nothing else, so a
  sandbox reaches none of the rest of Rail. A Docker sandbox dials it on the sandbox network's gateway, which it makes
  first, trying again until Docker answers; a k8s host's pods dial it through a Service, on each of
  `Rail.sandbox_listen_addresses/0` (`0.0.0.0` in Rail's own pod).
  """
  use GenServer

  @retry_ms 5_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # A listener that could not bind its address exits, linked to this, and must not take it down: it tries again.
  @impl GenServer
  def init(_args) do
    Process.flag(:trap_exit, true)
    {:ok, nil, {:continue, :listen}}
  end

  @impl GenServer
  def handle_continue(:listen, state), do: {:noreply, listen(state)}

  @impl GenServer
  def handle_info(:listen, state), do: {:noreply, listen(state)}

  # One that was listening and went down takes this with it, so its supervisor starts them all again.
  def handle_info({:EXIT, pid, reason}, servers) when is_list(servers) do
    if pid in servers, do: {:stop, reason, servers}, else: {:noreply, servers}
  end

  def handle_info({:EXIT, _pid, _reason}, nil), do: {:noreply, nil}

  defp listen(nil) do
    docker? = Rail.sandbox_runtime() == :docker
    gateway = if docker?, do: [Rail.sandbox_network().gateway], else: []

    with :ok <- if(docker?, do: Rail.Tools.ensure_sandbox_network(), else: :ok),
         {:ok, servers} <- serve(gateway ++ Rail.sandbox_listen_addresses(), []) do
      servers
    else
      _not_yet ->
        Process.send_after(self(), :listen, @retry_ms)
        nil
    end
  end

  defp listen(servers), do: servers

  # One listener per address, or none: one that would not start takes the others down with it, to try again.
  defp serve([], servers), do: {:ok, Enum.reverse(servers)}

  defp serve([address | rest], servers) do
    {:ok, ip} = address |> String.to_charlist() |> :inet.parse_address()

    case Bandit.start_link(plug: RailWeb.SandboxSocketPlug, ip: ip, port: Rail.sandbox_listen_port()) do
      {:ok, server} ->
        serve(rest, [server | servers])

      {:error, reason} ->
        Enum.each(servers, &ThousandIsland.stop/1)
        {:error, reason}
    end
  end
end
