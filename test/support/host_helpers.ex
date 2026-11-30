defmodule RailTest.HostHelpers do
  @moduledoc """
  Hosts for tests: one added as an admin would, and a stand-in for its connected `rail-host` that answers Rail's calls.
  """

  alias Rail.Tools

  @doc "Adds a Mac host, returning `{host, token}`. `attrs` override the name, platforms and connection."
  def mac_host(attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          "name" => "mac-#{System.unique_integer([:positive])}",
          "engine" => "mac",
          "platforms" => ["web", "ios", "android"]
        },
        attrs
      )

    {:ok, %{host: host, token: token}} = Tools.create_sandbox_host(Rail.Scope.system_scope(), attrs)
    {host, token}
  end

  @doc """
  Connects a stand-in for `host_id`'s rail-host: a process registered as its connection that tells `owner`
  `{:host_call, method, params}` for each call and answers with `replies[method]` (a result, or a function of the
  params), `{:ok, %{}}` when it names none, and `{:host_got, message}` for anything else it is sent. Returns its pid.
  """
  def connect_host(host_id, owner, replies \\ %{}) do
    parent = self()

    pid =
      spawn_link(fn ->
        {:ok, _owner} = Registry.register(Rail.Tools.HostRegistry, host_id, nil)
        send(parent, {:host_connected, self()})
        answer(owner, replies)
      end)

    receive do
      {:host_connected, ^pid} -> pid
    end
  end

  defp answer(owner, replies) do
    receive do
      {:call, from, ref, method, params} ->
        send(owner, {:host_call, method, params})

        reply =
          case Map.get(replies, method, {:ok, %{}}) do
            fun when is_function(fun, 1) -> fun.(params)
            result -> result
          end

        send(from, {ref, reply})
        answer(owner, replies)

      other ->
        send(owner, {:host_got, other})
        answer(owner, replies)
    end
  end
end
