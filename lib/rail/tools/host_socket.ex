defmodule Rail.Tools.HostSocket do
  @moduledoc """
  One host's `rail-host`, connected: the control socket at `/sandbox/socket/host` it dials
  (`RailWeb.SandboxSocketController` upgrades to it). Over it the host says what it has and holds, and Rail asks it to
  create, start, stop and delete sandbox users. The protocol is docs/sandbox-hosts.md.
  """
  @behaviour WebSock

  import Ecto.Query
  import Rail.Tools.Utils.HostCacheParams

  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools.HostRegistry
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxHost
  alias Rail.Tools.Workers.ReconcileOsProcesses

  require Logger

  @ping_ms 20_000
  @call_timeout_ms to_timeout(minute: 2)
  @reported ["cpus", "memory_gb", "slots"]

  defstruct [:host_id, :version, :address, next_call: 1, calls: %{}]

  @doc "The connection for host `host_id`, or nil while it is not connected."
  def whereis(host_id) do
    case Registry.lookup(HostRegistry, host_id) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  @doc """
  Calls `method` on host `host_id` and waits for its reply. Returns `{:ok, result}`, `{:error, error}` as the host said
  it, `{:error, :host_offline}` when it is not connected or drops before replying, or `{:error, :timeout}`.
  """
  def call(host_id, method, params, timeout \\ @call_timeout_ms) do
    with pid when is_pid(pid) <- whereis(host_id) || {:error, :host_offline} do
      ref = Process.monitor(pid)
      send(pid, {:call, self(), ref, method, params})

      receive do
        {^ref, result} ->
          Process.demonitor(ref, [:flush])
          result

        {:DOWN, ^ref, :process, _pid, _reason} ->
          {:error, :host_offline}
      after
        timeout ->
          Process.demonitor(ref, [:flush])
          {:error, :timeout}
      end
    end
  end

  @doc """
  Calls `method` on host `host_id` without waiting for its reply, when it is connected. Returns `:ok` either way: a host
  that is not connected settles what it missed when it next says hello.
  """
  def tell(host_id, method, params) do
    case whereis(host_id) do
      pid when is_pid(pid) -> send(pid, {:tell, method, params})
      nil -> :ok
    end

    :ok
  end

  @doc "Closes host `host_id`'s connection, if it has one, as when its token is replaced or it is removed."
  def disconnect(host_id) do
    case whereis(host_id) do
      pid when is_pid(pid) -> send(pid, :disconnect)
      nil -> :ok
    end

    :ok
  end

  @doc """
  The state of a connection whose request carried `headers` (lowercase names) and came `via` `:private` (loopback or
  a private network) or `{:access, client_id}` (through Cloudflare Access), from `address`. `:error` unless its token
  names a host that is not removed and that connects that way.
  """
  def connect(headers, via, address) when is_list(headers) do
    with {:ok, host} <- authorize(headers, via) do
      version = with {_name, version} <- List.keyfind(headers, "x-rail-host", 0), do: version
      {:ok, %__MODULE__{host_id: host.id, version: version, address: address}}
    end
  end

  @doc """
  The host whose token a request carrying `headers` (lowercase names) holds, as `{:ok, host}`, when the host is not
  removed and the request came `via` the way it connects; `:error` otherwise. What `rail-host` fetches over HTTP, its
  project archives and the runner, is let out on this.
  """
  def authorize(headers, via) when is_list(headers) do
    with {_name, token} <- List.keyfind(headers, "x-rail-host-token", 0),
         %SandboxHost{} = host <-
           Repo.one(from h in SandboxHost, where: h.token_hash == ^SandboxHost.hash_token(token) and is_nil(h.removed_at)),
         true <- came_as?(host, via) do
      {:ok, host}
    else
      _refused -> :error
    end
  end

  # A host that reconnects before its last socket noticed it was gone takes the name over.
  @impl true
  def init(%__MODULE__{host_id: host_id} = state) do
    case Registry.register(HostRegistry, host_id, nil) do
      {:ok, _owner} ->
        {:ok, state}

      {:error, {:already_registered, old}} ->
        ref = Process.monitor(old)
        Process.exit(old, :kill)

        receive do
          {:DOWN, ^ref, :process, ^old, _reason} -> init(state)
        end
    end
  end

  @impl true
  def handle_in({text, opcode: :text}, state), do: text |> Jason.decode!() |> message(state)

  # No channel carries bytes on the control socket yet.
  def handle_in({_bytes, opcode: :binary}, state), do: {:stop, :normal, state}

  @impl true
  def handle_control(_ping_or_pong, state), do: {:ok, state}

  @impl true
  def handle_info({:call, from, ref, method, params}, state) do
    {frame, state} = start_call(state, {from, ref}, method, params)
    {:push, [frame], state}
  end

  def handle_info({:tell, method, params}, state) do
    {[frame], state} = queue_call({[], state}, method, params)
    {:push, [frame], state}
  end

  def handle_info(:disconnect, state), do: {:stop, :normal, state}

  def handle_info(_other, state), do: {:ok, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.calls, fn
      {_id, {from, ref}} -> send(from, {ref, {:error, :host_offline}})
      {_id, nil} -> :ok
    end)

    with %SandboxHost{} = host <- Repo.get(SandboxHost, state.host_id) do
      host |> SandboxHost.connection_changeset(%{seen_at: DateTime.utc_now()}) |> Repo.update!()
    end

    Phoenix.PubSub.broadcast(Rail.PubSub, "sandbox_hosts", {:sandbox_host_changed, state.host_id})
    :ok
  end

  # What the host holds is brought in line with what Rail has: a sandbox Rail ended is deleted, one Rail stopped is
  # stopped, and one Rail thinks is up that the host no longer runs is marked stopped.
  defp message(%{"t" => "hello", "sandboxes" => sandboxes} = hello, state) do
    now = DateTime.utc_now()
    reported = hello |> Map.take(@reported ++ ["os", "arch"]) |> Map.put("version", hello["version"] || state.version)

    SandboxHost
    |> Repo.get!(state.host_id)
    |> SandboxHost.connection_changeset(%{reported: reported, connected_at: now, seen_at: now, address: state.address})
    |> Repo.update!()

    held = Map.new(sandboxes, &{&1["id"], &1["state"]})
    ours = Repo.all(from s in Sandbox, where: s.host_id == ^state.host_id and s.status != :ended)
    known = Map.new(ours, &{&1.id, &1})

    for %Sandbox{} = sandbox <- ours, Sandbox.live?(sandbox), held[sandbox.id] != "running", do: stopped(sandbox)

    {frames, state} =
      Enum.reduce(held, {[], state}, fn {id, held_state}, acc -> settle(acc, id, held_state, known[id]) end)

    # Each project's cache, which the host builds when it hasn't one at that commit.
    {frames, state} = Enum.reduce(cache_params(), {frames, state}, &queue_call(&2, "cache", &1))

    {:ok, _job} = %{} |> ReconcileOsProcesses.new() |> Oban.insert()
    changed(state)
    {:push, [json(%{t: "welcome", host: state.host_id, ping_ms: @ping_ms}) | Enum.reverse(frames)], state}
  end

  defp message(%{"t" => "capacity"} = capacity, state) do
    host = Repo.get!(SandboxHost, state.host_id)
    reported = Map.merge(host.reported, Map.take(capacity, @reported))
    host |> SandboxHost.connection_changeset(%{reported: reported}) |> Repo.update!()
    changed(state)
    {:ok, state}
  end

  defp message(%{"t" => "state", "sandbox" => id, "state" => held_state} = message, state)
       when held_state in ["stopped", "gone"] do
    case Repo.one(from s in Sandbox, where: s.id == ^id and s.host_id == ^state.host_id and s.status != :ended) do
      %Sandbox{} = sandbox ->
        Logger.info("Host #{state.host_id} says sandbox #{id} is #{held_state}: #{message["reason"]}")
        if held_state == "gone", do: ended(sandbox), else: stopped(sandbox)
        Phoenix.PubSub.broadcast(Rail.PubSub, "sandboxes", :sandboxes_changed)

      nil ->
        :ok
    end

    {:ok, state}
  end

  defp message(%{"t" => "reply", "id" => id} = reply, state) do
    {waiter, calls} = Map.pop(state.calls, id)
    result = if reply["ok"], do: {:ok, reply["result"]}, else: {:error, reply["error"]}

    case waiter do
      {from, ref} -> send(from, {ref, result})
      nil -> :ok
    end

    {:ok, %{state | calls: calls}}
  end

  defp message(%{"t" => "cached", "project" => project, "commit" => commit} = cached, state) do
    if cached["ok"],
      do: Logger.info("Host #{state.host_id} has project #{project}'s cache at #{commit}"),
      else:
        Logger.warning(
          "Host #{state.host_id} could not build project #{project}'s cache at #{commit}: #{cached["error"]}"
        )

    {:ok, state}
  end

  defp message(%{"t" => _other}, state), do: {:ok, state}

  defp cache_params do
    from(p in Project, where: p.active and not is_nil(p.mac_setup_command) and p.mac_setup_command != "")
    |> Repo.all()
    |> Enum.map(&host_cache_params/1)
    |> Enum.reject(&is_nil/1)
  end

  defp settle({frames, state}, id, _held_state, nil), do: queue_call({frames, state}, "delete", %{sandbox: id})

  defp settle({frames, state}, id, "running", %Sandbox{status: :stopped}),
    do: queue_call({frames, state}, "stop", %{sandbox: id, grace_ms: 10_000})

  defp settle(acc, _id, _held_state, %Sandbox{}), do: acc

  # A call whose reply nobody waits for: the next hello settles anything it left undone.
  defp queue_call({frames, state}, method, params) do
    {frame, state} = start_call(state, nil, method, params)
    {[frame | frames], state}
  end

  defp stopped(%Sandbox{} = sandbox) do
    sandbox
    |> Sandbox.changeset(%{status: :stopped, token_hash: nil, stopped_at: DateTime.utc_now()})
    |> Repo.update!()
  end

  defp ended(%Sandbox{} = sandbox) do
    sandbox
    |> Sandbox.changeset(%{status: :ended, token_hash: nil, ended_at: DateTime.utc_now()})
    |> Repo.update!()
  end

  defp changed(state) do
    Phoenix.PubSub.broadcast(Rail.PubSub, "sandbox_hosts", {:sandbox_host_changed, state.host_id})
  end

  defp start_call(state, waiter, method, params) do
    id = "c#{state.next_call}"
    frame = json(%{t: "call", id: id, method: method, params: params})
    {frame, %{state | next_call: state.next_call + 1, calls: Map.put(state.calls, id, waiter)}}
  end

  defp came_as?(%SandboxHost{connection: :private}, :private), do: true

  defp came_as?(%SandboxHost{connection: :access, access_client_id: expected}, {:access, client_id}),
    do: expected in [nil, ""] or expected == client_id

  defp came_as?(%SandboxHost{}, _via), do: false

  defp json(message), do: {:text, Jason.encode!(message)}
end
