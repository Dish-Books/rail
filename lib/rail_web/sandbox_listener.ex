defmodule RailWeb.SandboxListener do
  @moduledoc """
  Where a Docker sandbox's runner dials Rail: a listener of its own on the sandbox network's gateway that serves
  `/sandbox/socket` and nothing else, so a sandbox reaches none of the rest of Rail. It makes the network first, and
  until Docker answers it tries again.
  """
  use GenServer

  @retry_ms 5_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_args), do: {:ok, nil, {:continue, :listen}}

  @impl GenServer
  def handle_continue(:listen, state), do: {:noreply, listen(state)}

  @impl GenServer
  def handle_info(:listen, state), do: {:noreply, listen(state)}

  defp listen(nil) do
    {:ok, gateway} = Rail.sandbox_network().gateway |> String.to_charlist() |> :inet.parse_address()

    with :ok <- Rail.Tools.ensure_sandbox_network(),
         {:ok, server} <-
           Bandit.start_link(plug: RailWeb.SandboxSocketPlug, ip: gateway, port: Rail.sandbox_listen_port()) do
      server
    else
      _not_yet ->
        Process.send_after(self(), :listen, @retry_ms)
        nil
    end
  end

  defp listen(server), do: server
end
