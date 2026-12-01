defmodule Rail.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # Each context supervises its own processes, so the tree lists the contexts and
    # the infrastructure they all share.
    children =
      Enum.reject(
        [
          Rail.Vault,
          Rail.Repo,
          {Oban, Application.fetch_env!(:rail, Oban)},
          {Phoenix.PubSub, name: Rail.PubSub, dispatcher: Application.get_env(:rail, :pubsub_dispatcher, Phoenix.PubSub)},
          {Task.Supervisor, name: Rail.TaskSupervisor},
          (Rail.goth_enabled?() && {Goth, name: Rail.Goth}) || nil,
          {Registry, keys: :unique, name: Rail.Mcp.PassRegistry},
          Rail.Tools,
          Rail.Triage,
          RailWeb.Endpoint,
          ((Rail.sandbox_runtime() == :docker or Rail.sandbox_listen_addresses() != []) && RailWeb.SandboxListener) ||
            nil,
          {RailWeb.Mcp.Server, transport: {:streamable_http, start: true}}
        ],
        &is_nil/1
      )

    opts = [strategy: :one_for_one, name: Rail.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @impl true
  def config_change(changed, _new, removed) do
    RailWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
