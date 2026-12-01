defmodule Rail.Tools.HostSocket do
  @moduledoc """
  One Mac's `rail-host`, connected: the control socket at `/sandbox/socket/host` it dials
  (`RailWeb.SandboxSocketController` upgrades to it). Over it the Mac says what it has and holds, Rail asks it to
  create, stop and delete each task's macOS user, and a `tcp` channel carries one SSH session from a task's pod to the
  Mac's sshd, which `Rail.Tools.RunnerSocket` bridges from the pod's `mac` channel. The protocol is
  docs/sandbox-hosts.md.
  """
  @behaviour WebSock

  import Ecto.Query
  import Rail.Tools.Utils.HostCacheParams

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools.HostRegistry
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.SandboxHost
  alias Rail.Tools.Workers.ReconcileOsProcesses

  require Logger

  @ping_ms 20_000
  @call_timeout_ms to_timeout(minute: 2)
  @reported ["cpus", "memory_gb", "slots"]
  @window 1_048_576
  @max_payload 65_536

  defstruct [:host_id, :version, :address, next_call: 1, calls: %{}, next_ch: 1, chans: %{}]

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

  @doc """
  Opens a `tcp` channel to the sshd of host `host_id`, for the macOS user of `sandbox`, owned by the calling process,
  which gets `{:mac_data, owner_ch, bytes}`, `{:mac_eof, owner_ch}` and `{:mac_closed, owner_ch, error}` and talks back
  with `tcp_send/3`, `tcp_eof/2` and `tcp_close/2`. The channel goes when its owner does. Returns `{:ok, conn, ch}` or
  `{:error, :host_offline}`.
  """
  def open_tcp(host_id, sandbox, owner_ch) do
    with pid when is_pid(pid) <- whereis(host_id) || {:error, :host_offline} do
      ref = Process.monitor(pid)
      send(pid, {:open_tcp, self(), ref, sandbox, owner_ch})

      receive do
        {^ref, result} ->
          Process.demonitor(ref, [:flush])
          result

        {:DOWN, ^ref, :process, _pid, _reason} ->
          {:error, :host_offline}
      end
    end
  end

  @doc "Sends `bytes` to the Mac's sshd over `tcp` channel `ch`."
  def tcp_send(conn, ch, bytes) when is_pid(conn) and is_binary(bytes), do: send(conn, {:tcp_send, ch, bytes})

  @doc "Says nothing more goes to the Mac's sshd over `tcp` channel `ch`."
  def tcp_eof(conn, ch) when is_pid(conn), do: send(conn, {:tcp_eof, ch})

  @doc "Ends `tcp` channel `ch`."
  def tcp_close(conn, ch) when is_pid(conn), do: send(conn, {:tcp_close, ch})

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

  # What the Mac's sshd says on a `tcp` channel goes to its owner, and is acked at once: the owner holds it.
  def handle_in({<<ch::32, 0::8, offset::64, payload::binary>>, opcode: :binary}, state) do
    case state.chans do
      %{^ch => %{owner: owner, owner_ch: owner_ch, received: received} = chan} ->
        fresh = max(offset + byte_size(payload) - received, 0)
        if fresh > 0, do: send(owner, {:mac_data, owner_ch, binary_part(payload, byte_size(payload) - fresh, fresh)})
        chan = %{chan | received: received + fresh}
        ack = json(%{t: "ack", ch: ch, stream: 0, offset: offset + byte_size(payload)})
        {:push, [ack], %{state | chans: Map.put(state.chans, ch, chan)}}

      _unknown ->
        {:ok, state}
    end
  end

  def handle_in({_bytes, opcode: :binary}, state), do: {:ok, state}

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

  def handle_info({:open_tcp, from, ref, sandbox, owner_ch}, state) do
    ch = state.next_ch
    Process.monitor(from)
    chan = %{owner: from, owner_ch: owner_ch, queue: "", sent: 0, acked: 0, received: 0, eof: false}
    send(from, {ref, {:ok, self(), ch}})
    state = %{state | next_ch: ch + 1, chans: Map.put(state.chans, ch, chan)}
    {:push, [json(%{t: "open", ch: ch, kind: "tcp", sandbox: sandbox})], state}
  end

  def handle_info({:tcp_send, ch, bytes}, state) do
    case state.chans do
      %{^ch => chan} -> chan |> Map.update!(:queue, &(&1 <> bytes)) |> drain(ch, state)
      _gone -> {:ok, state}
    end
  end

  def handle_info({:tcp_eof, ch}, state) do
    case state.chans do
      %{^ch => chan} -> drain(%{chan | eof: true}, ch, state)
      _gone -> {:ok, state}
    end
  end

  def handle_info({:tcp_close, ch}, state) do
    case Map.pop(state.chans, ch) do
      {%{}, chans} -> {:push, [json(%{t: "close", ch: ch})], %{state | chans: chans}}
      {nil, _chans} -> {:ok, state}
    end
  end

  # An owner that goes takes its channels with it.
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {closed, chans} = Map.split_with(state.chans, &match?({_ch, %{owner: ^pid}}, &1))
    {:push, for({ch, _chan} <- closed, do: json(%{t: "close", ch: ch})), %{state | chans: chans}}
  end

  def handle_info(_other, state), do: {:ok, state}

  @impl true
  def terminate(_reason, state) do
    for {_ch, %{owner: owner, owner_ch: owner_ch}} <- state.chans,
        do: send(owner, {:mac_closed, owner_ch, "The Mac's connection to Rail dropped."})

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

  # What the Mac holds is brought in line with what Rail has: the user of a task that is gone or cleaned up is deleted,
  # and one whose task holds no grant there has its processes stopped.
  defp message(%{"t" => "hello", "sandboxes" => sandboxes} = hello, state) do
    now = DateTime.utc_now()

    reported =
      hello
      |> Map.take(@reported ++ ["os", "arch", "ssh_host_key"])
      |> Map.put("version", hello["version"] || state.version)

    SandboxHost
    |> Repo.get!(state.host_id)
    |> SandboxHost.connection_changeset(%{reported: reported, connected_at: now, seen_at: now, address: state.address})
    |> Repo.update!()

    held = Map.new(sandboxes, &{&1["id"], &1["state"]})

    lent =
      Repo.all(
        from g in MacGrant,
          where: g.host_id == ^state.host_id and is_nil(g.released_at) and g.expires_at > ^now,
          select: g.sandbox_id
      )

    tasks = Repo.all(from t in Task, where: t.id in ^Map.keys(held) and is_nil(t.cleaned_up_at), select: t.id)

    {frames, state} =
      Enum.reduce(held, {[], state}, fn {id, held_state}, acc ->
        settle(acc, id, held_state, id in lent, id in tasks)
      end)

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

  defp message(%{"t" => "state", "sandbox" => id, "state" => held_state} = message, state) do
    Logger.info("Host #{state.host_id} says task #{id}'s user is #{held_state}: #{message["reason"]}")
    {:ok, state}
  end

  defp message(%{"t" => "ack", "ch" => ch, "stream" => 0, "offset" => offset}, state) do
    case state.chans do
      %{^ch => %{acked: acked} = chan} -> drain(%{chan | acked: max(acked, offset)}, ch, state)
      _gone -> {:ok, state}
    end
  end

  defp message(%{"t" => "eof", "ch" => ch}, state) do
    case state.chans do
      %{^ch => %{owner: owner, owner_ch: owner_ch}} -> send(owner, {:mac_eof, owner_ch})
      _gone -> :ok
    end

    {:ok, state}
  end

  defp message(%{"t" => "close", "ch" => ch} = close, state) do
    case Map.pop(state.chans, ch) do
      {%{owner: owner, owner_ch: owner_ch}, chans} ->
        send(owner, {:mac_closed, owner_ch, close["error"]})
        {:ok, %{state | chans: chans}}

      {nil, _chans} ->
        {:ok, state}
    end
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
    from(p in Project, where: p.active)
    |> Repo.all()
    |> Enum.map(&host_cache_params/1)
    |> Enum.reject(&is_nil/1)
  end

  defp settle(acc, _id, _held_state, true = _lent, _task?), do: acc
  defp settle(acc, id, _held_state, false, false), do: queue_call(acc, "delete", %{sandbox: id})
  defp settle(acc, id, "running", false, true), do: queue_call(acc, "stop", %{sandbox: id, grace_ms: 10_000})
  defp settle(acc, _id, _held_state, false, true), do: acc

  # A call whose reply nobody waits for: the next hello settles anything it left undone.
  defp queue_call({frames, state}, method, params) do
    {frame, state} = start_call(state, nil, method, params)
    {[frame | frames], state}
  end

  defp changed(state) do
    Phoenix.PubSub.broadcast(Rail.PubSub, "sandbox_hosts", {:sandbox_host_changed, state.host_id})
  end

  defp start_call(state, waiter, method, params) do
    id = "c#{state.next_call}"
    frame = json(%{t: "call", id: id, method: method, params: params})
    {frame, %{state | next_call: state.next_call + 1, calls: Map.put(state.calls, id, waiter)}}
  end

  # What goes to the Mac's sshd goes as far as its window allows, and an eof follows once all of it is sent.
  defp drain(chan, ch, state) do
    room = max(@window - (chan.sent - chan.acked), 0)
    size = min(room, byte_size(chan.queue))
    <<sending::binary-size(^size), rest::binary>> = chan.queue
    frames = chunks(ch, chan.sent, sending)
    chan = %{chan | queue: rest, sent: chan.sent + size}

    if chan.eof == true and rest == "" do
      {:push, Enum.concat(frames, [json(%{t: "eof", ch: ch, stream: 0})]),
       %{state | chans: Map.put(state.chans, ch, %{chan | eof: :sent})}}
    else
      {:push, frames, %{state | chans: Map.put(state.chans, ch, chan)}}
    end
  end

  defp chunks(_ch, _offset, ""), do: []

  defp chunks(ch, offset, bytes) do
    size = min(byte_size(bytes), @max_payload)
    <<payload::binary-size(^size), rest::binary>> = bytes
    [{:binary, <<ch::32, 0::8, offset::64, payload::binary>>} | chunks(ch, offset + size, rest)]
  end

  defp came_as?(%SandboxHost{connection: :private}, :private), do: true

  defp came_as?(%SandboxHost{connection: :access, access_client_id: expected}, {:access, client_id}),
    do: expected in [nil, ""] or expected == client_id

  defp came_as?(%SandboxHost{}, _via), do: false

  defp json(message), do: {:text, Jason.encode!(message)}
end
