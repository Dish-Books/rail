defmodule Rail.Tools.Actions.EnsureSandboxNetwork do
  @moduledoc false

  alias Rail.Tools.Clients.Docker

  @doc """
  Makes sure the Docker network sandboxes run on is there: a bridge of its own on `Rail.sandbox_network/0`'s subnet,
  its sandboxes cut off from each other, its bridge named after it so the host's firewall can tell its traffic apart.
  Returns `:ok` or `{:error, reason}`.
  """
  def ensure_sandbox_network do
    %{name: name, subnet: subnet, gateway: gateway} = Rail.sandbox_network()

    case Docker.inspect_network(name) do
      {:ok, _network} ->
        :ok

      {:error, {:docker_api_error, 404, _body}} ->
        body = %{
          "Name" => name,
          "Driver" => "bridge",
          "IPAM" => %{"Config" => [%{"Subnet" => subnet, "Gateway" => gateway}]},
          "Options" => %{
            "com.docker.network.bridge.name" => String.slice(name, 0, 15),
            "com.docker.network.bridge.enable_icc" => "false"
          },
          "Labels" => %{"dev.railai.sandbox-network" => "true"}
        }

        with {:ok, _created} <- Docker.create_network(body), do: :ok

      {:error, reason} ->
        {:error, reason}
    end
  end
end
