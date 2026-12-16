defmodule Rail.Tools.RunnerSocket do
  @moduledoc """
  One sandbox's runner, connected: the WebSocket at `/sandbox/socket` it dials (`RailWeb.SandboxSocketController`
  upgrades to it), and everything between it and Rail. The wire protocol is docs/sandbox-socket.md.

  It checks the task out first on every connection, and only then hands each process's output to its Follower, starts
  what is waiting, and answers calls. A `git` channel is bridged to `git upload-pack` or `git receive-pack` on the
  task's repo, made again first when Rail's disk has lost it, whose pushes it reads before receive-pack does. Files
  cross on channels of their own, `put` and `get`, in frames of at most 64 KiB, never inline in a control message.
  """
  @behaviour WebSock

  import Ecto.Query

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools.HostSocket
  alias Rail.Tools.RunnerRegistry
  alias Rail.Tools.SandboxProxy
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  require Logger

  @window 1_048_576
  @ping_ms 20_000
  @max_payload 65_536
  @call_timeout_ms to_timeout(minute: 5)
  @services ["git-upload-pack", "git-receive-pack"]
  @http_kinds ["claude", "mcp"]
  @max_request_body 64 * 1_048_576
  @signals %{"TERM" => 143, "KILL" => 137, "INT" => 130, "HUP" => 129}

  defstruct [
    :sandbox_id,
    :task_id,
    :pass,
    :runner,
    ready?: false,
    failed: nil,
    known: MapSet.new(),
    next_ch: 1,
    next_call: 1,
    procs: %{},
    chans: %{},
    calls: %{},
    http_pids: %{},
    transfers: %{},
    waiting: []
  ]

  @doc """
  The connection for sandbox `sandbox_id`, or nil while its runner is not connected.
  """
  def whereis(sandbox_id) do
    case Registry.lookup(RunnerRegistry, sandbox_id) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  @doc """
  Hands process `id`'s output to `follower`: from `out` and `err` when the runner holds the process, else by starting
  it from `exec`, a decoded `exec` message without its `t`, `id` and `ch`, whose files carry their `bytes` or their
  `data` in base64. With no `exec` and nothing held, the
  follower is told `{:runner_lost, id}`.
  """
  def follow(conn, id, follower, out, err, exec) when is_pid(conn) do
    send(conn, {:follow, follower, id, out, err, exec})
    :ok
  end

  @doc "Says everything before `offset` of process `id`'s `stream` is safe with Rail."
  def ack(conn, id, stream, offset) when is_pid(conn), do: send(conn, {:ack_proc, id, stream, offset})

  @doc "Says process `id` is settled, so the runner may let its spool go."
  def done(conn, id) when is_pid(conn), do: send(conn, {:done, id})

  @doc "Signals process `id`'s group in sandbox `sandbox_id`, when its runner is connected."
  def signal(sandbox_id, id, signal) when signal in ["TERM", "KILL"] do
    case whereis(sandbox_id) do
      pid when is_pid(pid) -> send(pid, {:signal, id, signal})
      nil -> :ok
    end

    :ok
  end

  @doc """
  Opens a channel from Rail to the browser listening on `port` on sandbox `sandbox_id`'s loopback, for `handler`: it
  is sent `{:devtools_data, ch, bytes}` for what the browser says and `{:devtools_closed, ch}` once the channel is
  over, and talks back with `devtools_send/3` and `devtools_close/2`. The channel goes when `handler` does. Returns
  `{:ok, conn, ch}`, or `{:error, :not_running}` when no runner is connected and ready.
  """
  def open_devtools(sandbox_id, handler, port) when is_pid(handler) and is_integer(port) do
    with pid when is_pid(pid) <- whereis(sandbox_id) || {:error, :not_running} do
      ref = Process.monitor(pid)
      send(pid, {:open_devtools, self(), ref, handler, port})

      receive do
        {^ref, result} ->
          Process.demonitor(ref, [:flush])
          result

        {:DOWN, ^ref, :process, _pid, _reason} ->
          {:error, :not_running}
      end
    end
  end

  @doc "Sends `bytes` to the browser over devtools channel `ch`."
  def devtools_send(conn, ch, bytes) when is_pid(conn) and is_binary(bytes), do: send(conn, {:devtools_send, ch, bytes})

  @doc "Ends devtools channel `ch`."
  def devtools_close(conn, ch) when is_pid(conn), do: send(conn, {:devtools_close, ch})

  @doc """
  Calls `method` on sandbox `sandbox_id`'s runner and waits for its reply. Returns `{:ok, result}`, `{:error, error}`
  as the runner said it, `{:error, :not_running}` when no runner is connected and ready, or `{:error, :timeout}`.
  """
  def call(sandbox_id, method, params, timeout \\ @call_timeout_ms) do
    with pid when is_pid(pid) <- whereis(sandbox_id) || {:error, :not_running} do
      ref = Process.monitor(pid)
      send(pid, {:call, self(), ref, method, params})

      receive do
        {^ref, result} ->
          Process.demonitor(ref, [:flush])
          result

        {:DOWN, ^ref, :process, _pid, _reason} ->
          {:error, :not_running}
      after
        timeout ->
          Process.demonitor(ref, [:flush])
          {:error, :timeout}
      end
    end
  end

  @doc """
  Writes `files`, each `%{path: path, data: binary, mode: mode}`, into sandbox `sandbox_id` as its commands' user,
  each on a `put` channel of its own, and waits until the runner has every one in place. Returns `:ok`,
  `{:error, :not_running}`, `{:error, :timeout}`, or `{:error, error}` naming the first file the runner refused.
  """
  def put_files(sandbox_id, files, timeout \\ @call_timeout_ms) when is_list(files) do
    await(sandbox_id, {:put_files, files}, timeout)
  end

  @doc """
  Brings the file at `path` in sandbox `sandbox_id` to `dest` on Rail's disk, on a `get` channel, checking its size
  and SHA-256 before moving it into place. Returns `:ok`, `{:error, :missing}`, `{:error, :not_running}`,
  `{:error, :timeout}` or `{:error, error}`.
  """
  def get_file(sandbox_id, path, dest, timeout \\ @call_timeout_ms) when is_binary(path) and is_binary(dest) do
    await(sandbox_id, {:get_file, path, dest}, timeout)
  end

  @doc """
  The state of a connection whose request carried `headers` (lowercase names, as Plug has them), or `:error` when they
  name no sandbox that may connect: its token must be one a live sandbox was started with, and its pod dials Rail on
  its private address, so it connects only `via` a private peer.
  """
  def connect(headers, via \\ :private) when is_list(headers) do
    with {_name, token} <- List.keyfind(headers, "x-rail-sandbox-token", 0),
         %Sandbox{} = sandbox <-
           Repo.one(
             from s in Sandbox,
               where: s.token_hash == ^:crypto.hash(:sha256, token) and s.status in [:starting, :running]
           ),
         :private <- via do
      runner = with {_name, version} <- List.keyfind(headers, "x-rail-runner", 0), do: version
      pass = if sandbox.kind == :pass, do: %{}
      {:ok, %__MODULE__{sandbox_id: sandbox.id, task_id: sandbox.task_id, pass: pass, runner: runner}}
    else
      _unknown -> :error
    end
  end

  @impl true
  def init(%__MODULE__{sandbox_id: sandbox_id} = state) do
    case Registry.register(RunnerRegistry, sandbox_id, nil) do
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

  def handle_in({<<ch::32, stream::8, offset::64, payload::binary>>, opcode: :binary}, state) do
    data(Map.get(state.chans, ch), ch, stream, offset, payload, state)
  end

  @impl true
  def handle_control(_ping_or_pong, state), do: {:ok, state}

  @impl true
  def handle_info({:follow, follower, id, out, err, exec}, %__MODULE__{ready?: false, failed: nil} = state) do
    {:ok, %{state | waiting: [{follower, id, out, err, exec} | state.waiting]}}
  end

  def handle_info({:follow, follower, id, _out, _err, _exec}, %__MODULE__{ready?: false} = state) do
    send(follower, {:runner_failed, id, state.failed})
    {:ok, state}
  end

  def handle_info({:follow, follower, id, out, err, exec}, state) do
    {frames, state} = attach(state, follower, id, out, err, exec)
    {:push, frames, state}
  end

  def handle_info({:transfer, from, ref, _request}, %__MODULE__{ready?: false} = state) do
    send(from, {ref, {:error, :not_running}})
    {:ok, state}
  end

  def handle_info({:transfer, from, ref, {:put_files, files}}, state) do
    put(state, {:reply, from, ref}, files)
  end

  def handle_info({:transfer, from, ref, {:get_file, path, dest}}, state) do
    ch = state.next_ch
    temporary = Path.join(Path.dirname(dest), ".#{Path.basename(dest)}.#{ch}.#{System.unique_integer([:positive])}.part")

    case File.mkdir_p(Path.dirname(dest)) do
      :ok ->
        {:ok, io} = File.open(temporary, [:write, :binary, :raw])
        get = %{from: from, ref: ref, dest: dest, temporary: temporary, io: io, size: 0, hash: :crypto.hash_init(:sha256)}
        state = %{state | next_ch: ch + 2, chans: Map.put(state.chans, ch, %{get: get})}
        {:push, [json(%{t: "get", ch: ch, path: path})], state}

      {:error, reason} ->
        send(from, {ref, {:error, "#{Path.dirname(dest)}: #{:file.format_error(reason)}"}})
        {:ok, state}
    end
  end

  def handle_info({:ack_proc, id, stream, offset}, state) do
    case state.procs do
      %{^id => %{ch: ch}} -> {:push, [json(%{t: "ack", ch: ch, stream: stream, offset: offset})], state}
      _detached -> {:ok, state}
    end
  end

  def handle_info({:done, id}, state) do
    {:push, [json(%{t: "done", id: id})], forget(state, id)}
  end

  def handle_info({:signal, id, signal}, state), do: {:push, [json(%{t: "signal", id: id, signal: signal})], state}

  def handle_info({:call, from, ref, _method, _params}, %__MODULE__{ready?: false} = state) do
    send(from, {ref, {:error, :not_running}})
    {:ok, state}
  end

  def handle_info({:call, from, ref, method, params}, state) do
    {frame, state} = start_call(state, {from, ref}, method, params)
    {:push, [frame], state}
  end

  def handle_info({:signed, id, result}, state) do
    reply =
      case result do
        {:ok, signature} -> %{t: "signed", id: id, signature: signature}
        {:error, error} -> %{t: "signed", id: id, error: to_string(error)}
      end

    {:push, [json(reply)], state}
  end

  def handle_info({port, {:data, bytes}}, state) when is_port(port) do
    case Enum.find(state.chans, fn {_ch, chan} -> match?(%{port: ^port}, chan) end) do
      {ch, chan} -> chan |> Map.update!(:queue, &(&1 <> bytes)) |> drain(ch, state)
      nil -> {:ok, state}
    end
  end

  def handle_info({:git_repo, ch, result}, state) do
    case state.chans do
      %{^ch => %{restoring: _service} = chan} -> git_restored(ch, result, chan, state)
      _gone -> {:ok, state}
    end
  end

  def handle_info({port, {:exit_status, code}}, state) when is_port(port) do
    case Enum.find(state.chans, fn {_ch, chan} -> match?(%{port: ^port}, chan) end) do
      {ch, chan} -> drain(%{chan | exit: code}, ch, state)
      nil -> {:ok, state}
    end
  end

  def handle_info({:http_head, ch, status, headers}, state) do
    case state.chans do
      %{^ch => %{http: _kind}} -> {:push, [json(%{t: "head", ch: ch, status: status, headers: Map.new(headers)})], state}
      _gone -> {:ok, state}
    end
  end

  def handle_info({:open_devtools, from, ref, _handler, _port}, %__MODULE__{ready?: false} = state) do
    send(from, {ref, {:error, :not_running}})
    {:ok, state}
  end

  def handle_info({:open_devtools, from, ref, handler, port}, state) do
    ch = state.next_ch
    Process.monitor(handler)
    chan = %{devtools: handler, queue: "", sent: 0, acked: 0, exit: nil}
    send(from, {ref, {:ok, self(), ch}})
    state = %{state | next_ch: ch + 2, chans: Map.put(state.chans, ch, chan)}
    {:push, [json(%{t: "open", ch: ch, kind: "devtools", port: port})], state}
  end

  def handle_info({:devtools_send, ch, bytes}, state) do
    case state.chans do
      %{^ch => %{devtools: _handler} = chan} -> chan |> Map.update!(:queue, &(&1 <> bytes)) |> drain(ch, state)
      _gone -> {:ok, state}
    end
  end

  def handle_info({:devtools_close, ch}, state) do
    case Map.pop(state.chans, ch) do
      {%{devtools: _handler}, chans} -> {:push, [json(%{t: "close", ch: ch})], %{state | chans: chans}}
      {_gone, _chans} -> {:ok, state}
    end
  end

  def handle_info({:mac_data, ch, bytes}, state) do
    case state.chans do
      %{^ch => %{mac: _host} = chan} -> chan |> Map.update!(:queue, &(&1 <> bytes)) |> drain(ch, state)
      _gone -> {:ok, state}
    end
  end

  def handle_info({:mac_eof, ch}, state) do
    case state.chans do
      %{^ch => %{mac: _host}} -> {:push, [json(%{t: "eof", ch: ch, stream: 0})], state}
      _gone -> {:ok, state}
    end
  end

  def handle_info({:mac_closed, ch, error}, state) do
    case Map.pop(state.chans, ch) do
      {%{mac: _host}, chans} ->
        close = if error, do: %{t: "close", ch: ch, error: error}, else: %{t: "close", ch: ch}
        {:push, [json(close)], %{state | chans: chans}}

      {_other, _chans} ->
        {:ok, state}
    end
  end

  def handle_info({:http_body, ch, bytes}, state) do
    case state.chans do
      %{^ch => %{http: _kind} = chan} -> chan |> Map.update!(:queue, &(&1 <> bytes)) |> drain(ch, state)
      _gone -> {:ok, state}
    end
  end

  def handle_info({:http_end, ch}, state) do
    case state.chans do
      %{^ch => %{http: _kind} = chan} -> drain(%{chan | exit: :ok}, ch, state)
      _gone -> {:ok, state}
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, reason}, state) when is_map_key(state.http_pids, pid) do
    {ch, http_pids} = Map.pop(state.http_pids, pid)
    state = %{state | http_pids: http_pids}

    case state.chans do
      %{^ch => %{exit: nil}} when reason != :normal ->
        close = json(%{t: "close", ch: ch, error: "Rail failed answering the request"})
        {:push, [close], %{state | chans: Map.delete(state.chans, ch)}}

      _answered ->
        {:ok, state}
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    detached =
      for {id, %{pid: ^pid}} <- state.procs, reduce: state do
        acc -> %{acc | procs: Map.delete(acc.procs, id), chans: Map.delete(acc.chans, acc.procs[id].ch)}
      end

    case Map.split_with(detached.chans, &match?({_ch, %{devtools: ^pid}}, &1)) do
      {none, _chans} when map_size(none) == 0 -> {:ok, detached}
      {closed, chans} -> {:push, for({ch, _chan} <- closed, do: json(%{t: "close", ch: ch})), %{detached | chans: chans}}
    end
  end

  def handle_info(_other, state), do: {:ok, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.procs, fn {id, %{pid: pid}} -> send(pid, {:runner_down, id}) end)
    for {_ch, %{port: port}} <- state.chans, do: close_port(port)
    for {pid, _ch} <- state.http_pids, do: Process.exit(pid, :kill)
    for {ch, %{devtools: handler}} <- state.chans, do: send(handler, {:devtools_closed, ch})
    for {_ch, %{mac: host, host_ch: host_ch}} <- state.chans, do: HostSocket.tcp_close(host, host_ch)
    :ok
  end

  defp await(sandbox_id, request, timeout) do
    with pid when is_pid(pid) <- whereis(sandbox_id) || {:error, :not_running} do
      ref = Process.monitor(pid)
      send(pid, {:transfer, self(), ref, request})

      receive do
        {^ref, result} ->
          Process.demonitor(ref, [:flush])
          result

        {:DOWN, ^ref, :process, _pid, _reason} ->
          {:error, :not_running}
      after
        timeout ->
          Process.demonitor(ref, [:flush])
          {:error, :timeout}
      end
    end
  end

  defp message(%{"t" => "hello", "procs" => procs}, state) do
    now = DateTime.utc_now()
    sandbox = Repo.get!(Sandbox, state.sandbox_id)
    sandbox |> Sandbox.changeset(%{connected_at: now, runner_version: state.runner}) |> Repo.update!()
    held = Map.new(procs, &{&1["id"], &1})

    state = %{state | ready?: false, known: held |> Map.keys() |> MapSet.new(), procs: %{}, chans: %{}}
    welcome = json(%{t: "welcome", window: @window, ping_ms: @ping_ms})

    case checkout_params(state, sandbox) do
      :none ->
        {:push, frames, state} = replied({:checkout, held}, {:ok, %{}}, state)
        {:push, [welcome | frames], state}

      {:ok, params} ->
        {call, state} = start_call(state, {:checkout, held}, "checkout", params)
        {:push, [welcome, call], state}

      {:error, reason} ->
        {:ok, state} = replied({:checkout, held}, {:error, reason}, state)
        {:push, [welcome], state}
    end
  end

  defp message(%{"t" => "reply", "id" => id} = reply, state) do
    {waiter, calls} = Map.pop(state.calls, id)
    result = if reply["ok"], do: {:ok, reply["result"]}, else: {:error, reply["error"]}
    replied(waiter, result, %{state | calls: calls})
  end

  defp message(%{"t" => "started", "id" => id, "pid" => pid}, state) do
    case state.procs do
      %{^id => %{pid: follower}} -> send(follower, {:runner_started, id, pid})
      _unfollowed -> :ok
    end

    {:ok, state}
  end

  defp message(%{"t" => "exit", "id" => id} = exit, state) do
    info = %{
      code: exit_code(exit),
      oom: exit["oom"] == true,
      out: exit["out"],
      err: exit["err"]
    }

    case state.procs do
      %{^id => %{pid: pid}} ->
        send(pid, {:runner_exit, id, info})
        {:ok, state}

      _unfollowed ->
        if settled?(id), do: {:push, [json(%{t: "done", id: id})], forget(state, id)}, else: {:ok, state}
    end
  end

  defp message(%{"t" => "sign", "id" => id}, %__MODULE__{pass: %{}} = state) do
    {:push, [json(%{t: "signed", id: id, error: "A pass commits nothing, so Rail signs nothing for it."})], state}
  end

  defp message(%{"t" => "sign", "id" => id, "payload" => payload}, state) do
    conn = self()
    task = Repo.get!(Task, state.task_id)

    Elixir.Task.start(fn ->
      result =
        case Base.decode64(payload) do
          {:ok, bytes} -> Git.sign_commit(task, bytes)
          :error -> {:error, "the payload is not base64"}
        end

      send(conn, {:signed, id, result})
    end)

    {:ok, state}
  end

  defp message(%{"t" => "open", "ch" => ch, "kind" => "git"}, %__MODULE__{pass: %{}} = state) do
    {:push, [json(%{t: "close", ch: ch, error: "A pass has no repository of Rail's."})], state}
  end

  defp message(%{"t" => "open", "ch" => ch, "kind" => "git", "service" => service}, state) when service in @services do
    %Task{} = task = Repo.get!(Task, state.task_id)

    if File.dir?(Task.repo_path(task)) do
      {:ok, put_chan(state, ch, open_git(task, service))}
    else
      conn = self()
      Elixir.Task.start(fn -> send(conn, {:git_repo, ch, restore_repo(task)}) end)
      {:ok, put_chan(state, ch, %{restoring: service, task: task, held: []})}
    end
  end

  defp message(%{"t" => "open", "ch" => ch, "kind" => "mac"}, %__MODULE__{pass: %{}} = state) do
    {:push, [json(%{t: "close", ch: ch, error: "A pass is lent no Mac."})], state}
  end

  defp message(%{"t" => "open", "ch" => ch, "kind" => "mac"}, state) do
    now = DateTime.utc_now()

    grant =
      Repo.one(
        from g in MacGrant,
          where: g.task_id == ^state.task_id and is_nil(g.released_at) and g.expires_at > ^now,
          limit: 1
      )

    with %MacGrant{} <- grant || {:error, "No Mac is lent to this task now: call mac_connect first."},
         {:ok, host, host_ch} <- HostSocket.open_tcp(grant.host_id, grant.sandbox_id, ch) do
      {:ok, put_chan(state, ch, %{mac: host, host_ch: host_ch, queue: "", sent: 0, acked: 0, exit: nil})}
    else
      {:error, :host_offline} -> {:push, [json(%{t: "close", ch: ch, error: "The Mac is not connected to Rail."})], state}
      {:error, error} -> {:push, [json(%{t: "close", ch: ch, error: error})], state}
    end
  end

  defp message(%{"t" => "open", "ch" => ch, "kind" => kind, "method" => method, "path" => path} = open, state)
       when kind in @http_kinds and is_binary(method) and is_binary(path) do
    chan = %{http: kind, open: open, body: [], size: 0, queue: "", sent: 0, acked: 0, exit: nil}
    {:ok, put_chan(state, ch, chan)}
  end

  defp message(%{"t" => "open", "ch" => ch}, state) do
    {:push, [json(%{t: "close", ch: ch, error: "unsupported"})], state}
  end

  defp message(%{"t" => "eof", "ch" => ch, "stream" => 0} = eof, state) do
    case state.chans do
      %{^ch => %{get: _get}} -> got(eof, ch, state)
      _other -> eof(ch, state)
    end
  end

  defp message(%{"t" => "ack", "ch" => ch, "stream" => 0, "offset" => offset}, state) do
    case state.chans do
      %{^ch => %{acked: acked} = chan} -> drain(%{chan | acked: max(acked, offset)}, ch, state)
      _gone -> {:ok, state}
    end
  end

  defp message(%{"t" => "close", "ch" => ch} = close, state) do
    closed(close, ch, state)
  end

  defp message(%{"t" => _other}, state), do: {:ok, state}

  defp got(eof, ch, state) do
    {%{get: get}, chans} = Map.pop(state.chans, ch)
    File.close(get.io)
    hash = get.hash |> :crypto.hash_final() |> Base.encode16(case: :lower)

    result =
      cond do
        eof["size"] != get.size -> {:error, "#{get.dest}: got #{get.size} bytes of #{eof["size"]}"}
        eof["sha256"] != hash -> {:error, "#{get.dest}: its SHA-256 did not match what the runner sent"}
        true -> renamed(File.rename(get.temporary, get.dest), get.dest)
      end

    if result != :ok, do: File.rm(get.temporary)
    send(get.from, {get.ref, result})
    {:push, [json(%{t: "close", ch: ch})], %{state | chans: chans}}
  end

  defp eof(ch, state) do
    case state.chans do
      %{^ch => %{mac: host, host_ch: host_ch}} ->
        HostSocket.tcp_eof(host, host_ch)
        {:ok, state}

      %{^ch => %{http: kind, body: body} = chan} when is_list(body) ->
        conn = self()
        sandbox_id = state.sandbox_id
        bytes = body |> Enum.reverse() |> IO.iodata_to_binary()
        open = chan.open
        callers = [conn | Process.get(:"$callers", [])]

        {pid, _ref} =
          spawn_monitor(fn ->
            Process.put(:"$callers", callers)

            case kind do
              "claude" -> SandboxProxy.claude(conn, ch, sandbox_id, open, bytes)
              "mcp" -> SandboxProxy.mcp(conn, ch, sandbox_id, open, bytes)
            end
          end)

        state = %{state | http_pids: Map.put(state.http_pids, pid, ch)}
        {:ok, put_chan(state, ch, %{chan | body: nil, open: nil})}

      %{^ch => %{devtools: handler}} ->
        send(handler, {:devtools_closed, ch})
        {:push, [json(%{t: "close", ch: ch})], %{state | chans: Map.delete(state.chans, ch)}}

      _other ->
        {:ok, state}
    end
  end

  defp closed(close, ch, state) do
    case Map.pop(state.chans, ch) do
      {%{mac: host, host_ch: host_ch}, chans} ->
        HostSocket.tcp_close(host, host_ch)
        {:ok, %{state | chans: chans}}

      {%{put: transfer}, chans} ->
        settle_put(%{state | chans: chans}, transfer, close["error"])

      {%{get: get}, chans} ->
        File.close(get.io)
        File.rm(get.temporary)
        error = if close["code"] == 404, do: :missing, else: close["error"] || "the runner closed the file before its end"
        send(get.from, {get.ref, {:error, error}})
        {:ok, %{state | chans: chans}}

      {%{port: port}, chans} ->
        close_port(port)
        {:ok, %{state | chans: chans}}

      {%{restoring: _service}, chans} ->
        {:ok, %{state | chans: chans}}

      {%{devtools: handler}, chans} ->
        send(handler, {:devtools_closed, ch})
        {:ok, %{state | chans: chans}}

      {%{http: _kind}, chans} ->
        {stopped, http_pids} = Map.split_with(state.http_pids, fn {_pid, of} -> of == ch end)
        for {pid, _ch} <- stopped, do: Process.exit(pid, :kill)
        {:ok, %{state | chans: chans, http_pids: http_pids}}

      {_proc_or_nothing, _chans} ->
        {:ok, state}
    end
  end

  defp data({:proc, id}, _ch, stream, offset, payload, state) do
    %{pid: pid} = Map.fetch!(state.procs, id)
    send(pid, {:runner_data, id, stream, offset, payload})
    {:ok, state}
  end

  defp data(%{port: port, commands: buffer} = chan, ch, 0, offset, payload, state) when is_binary(buffer) do
    ack = json(%{t: "ack", ch: ch, stream: 0, offset: offset + byte_size(payload)})

    case push_commands(buffer <> payload) do
      :more ->
        {:push, [ack], put_chan(state, ch, %{chan | commands: buffer <> payload})}

      {:ok, updates, bytes} ->
        case Git.check_push_refs(chan.task, updates) do
          :ok ->
            Port.command(port, bytes)
            {:push, [ack], put_chan(state, ch, %{chan | commands: nil})}

          {:error, ref} ->
            close_port(port)
            error = "Rail takes pushes to its branch, refs/rail/wip and CI receipts only, not #{ref}."
            {:push, [json(%{t: "close", ch: ch, error: error})], %{state | chans: Map.delete(state.chans, ch)}}
        end
    end
  end

  defp data(%{restoring: _service, held: held} = chan, ch, 0, offset, payload, state) do
    {:ok, put_chan(state, ch, %{chan | held: [{offset, payload} | held]})}
  end

  defp data(%{port: port}, ch, 0, offset, payload, state) do
    Port.command(port, payload)
    {:push, [json(%{t: "ack", ch: ch, stream: 0, offset: offset + byte_size(payload)})], state}
  end

  defp data(%{http: _kind, body: body, size: size} = chan, ch, 0, offset, payload, state) when is_list(body) do
    if size + byte_size(payload) > @max_request_body do
      close = json(%{t: "close", ch: ch, error: "The request is over #{div(@max_request_body, 1_048_576)} MiB."})
      {:push, [close], %{state | chans: Map.delete(state.chans, ch)}}
    else
      chan = %{chan | body: [payload | body], size: size + byte_size(payload)}
      {:push, [json(%{t: "ack", ch: ch, stream: 0, offset: offset + byte_size(payload)})], put_chan(state, ch, chan)}
    end
  end

  defp data(%{mac: host, host_ch: host_ch}, ch, 0, offset, payload, state) do
    HostSocket.tcp_send(host, host_ch, payload)
    {:push, [json(%{t: "ack", ch: ch, stream: 0, offset: offset + byte_size(payload)})], state}
  end

  defp data(%{get: get}, ch, 0, offset, payload, state) do
    new = max(offset + byte_size(payload) - get.size, 0)

    get =
      if new > 0 do
        bytes = binary_part(payload, byte_size(payload) - new, new)
        :ok = IO.binwrite(get.io, bytes)
        %{get | size: get.size + new, hash: :crypto.hash_update(get.hash, bytes)}
      else
        get
      end

    ack = json(%{t: "ack", ch: ch, stream: 0, offset: offset + byte_size(payload)})
    {:push, [ack], put_chan(state, ch, %{get: get})}
  end

  defp data(%{devtools: handler}, ch, 0, offset, payload, state) do
    send(handler, {:devtools_data, ch, payload})
    {:push, [json(%{t: "ack", ch: ch, stream: 0, offset: offset + byte_size(payload)})], state}
  end

  defp data(_unknown, _ch, _stream, _offset, _payload, state), do: {:ok, state}

  defp checkout_params(%__MODULE__{pass: %{}}, %Sandbox{}), do: :none

  defp checkout_params(%__MODULE__{task_id: task_id}, %Sandbox{}) do
    %Task{} = task = Repo.preload(Repo.get!(Task, task_id), :project)
    Git.checkout_params(task.project, task)
  end

  defp restore_repo(%Task{} = task) do
    %Task{project: project} = task = Repo.preload(task, :project)
    Git.get_or_create_checkout(project, task)
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp open_git(%Task{} = task, service) do
    {executable, args, env} = Git.git_service(task, service)
    git_chan(executable, args, env, Task.repo_path(task), task, service)
  end

  defp git_restored(ch, {:ok, _checkout}, %{restoring: service, task: task, held: held}, state) do
    state = put_chan(state, ch, open_git(task, service))

    held
    |> Enum.reverse()
    |> Enum.reduce({:push, [], state}, fn
      {offset, payload}, {:push, frames, state} ->
        case data(Map.get(state.chans, ch), ch, 0, offset, payload, state) do
          {:push, more, state} -> {:push, frames ++ more, state}
          {:ok, state} -> {:push, frames, state}
        end
    end)
  end

  defp git_restored(ch, {:error, reason}, %{restoring: _service}, state) do
    Logger.warning(
      "Sandbox #{state.sandbox_id} asked for its task's repository, which Rail could not make again: #{inspect(reason)}"
    )

    error = "Rail lost the task's repository and could not make it again: #{describe(reason)}"
    frames = Enum.concat(chunks(ch, 0, err_pkt(error)), [json(%{t: "close", ch: ch, error: error})])
    {:push, frames, %{state | chans: Map.delete(state.chans, ch)}}
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)

  defp git_chan(executable, args, env, cd, task, service) do
    unset = for {key, _value} <- System.get_env(), not Map.has_key?(env, key), do: {String.to_charlist(key), false}

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stream,
        cd: cd,
        args: args,
        env: Enum.map(env, fn {key, value} -> {String.to_charlist(key), String.to_charlist(value)} end) ++ unset
      ])

    %{
      port: port,
      task: task,
      service: service,
      commands: if(service == "git-receive-pack", do: ""),
      queue: "",
      sent: 0,
      acked: 0,
      exit: nil
    }
  end

  defp attach(state, follower, id, out, err, exec) do
    ch = state.next_ch
    Process.monitor(follower)

    state = %{
      state
      | next_ch: ch + 2,
        procs: Map.put(state.procs, id, %{ch: ch, pid: follower}),
        chans: Map.put(state.chans, ch, {:proc, id})
    }

    cond do
      MapSet.member?(state.known, id) ->
        {[json(%{t: "resume", id: id, ch: ch, out: out, err: err})], state}

      is_map(exec) ->
        state = %{state | known: MapSet.put(state.known, id)}
        start_exec(state, follower, id, ch, exec)

      true ->
        send(follower, {:runner_lost, id})
        {[], forget(state, id)}
    end
  end

  defp start_call(state, waiter, method, params) do
    id = "c#{state.next_call}"
    frame = json(%{t: "call", id: id, method: method, params: params})
    {frame, %{state | next_call: state.next_call + 1, calls: Map.put(state.calls, id, waiter)}}
  end

  defp replied({:checkout, held}, {:ok, result}, state) do
    with %{"kept" => kept} <- result,
         do:
           Logger.warning(
             "Sandbox #{state.sandbox_id} kept its checkout behind Rail's branch (#{kept}): #{inspect(result["paths"])}"
           )

    sandbox = Repo.get!(Sandbox, state.sandbox_id)
    sandbox |> Sandbox.changeset(%{status: :running, ready_at: DateTime.utc_now()}) |> Repo.update!()
    Phoenix.PubSub.broadcast(Rail.PubSub, "sandboxes", :sandboxes_changed)

    live =
      Repo.all(
        from p in OsProcess,
          where: p.sandbox_id == ^state.sandbox_id and p.status in [:starting, :running],
          select: p.id
      )

    settled = held |> Map.keys() |> Enum.reject(&(&1 in live))

    frames =
      Enum.flat_map(settled, fn id ->
        done = json(%{t: "done", id: id})
        if held[id]["state"] == "running", do: [json(%{t: "signal", id: id, signal: "KILL"}), done], else: [done]
      end)

    Enum.each(live, &notify(state, &1, {:runner_up, self()}))

    state = %{state | ready?: true, failed: nil, known: Enum.reduce(settled, state.known, &MapSet.delete(&2, &1))}

    {frames, state} =
      state.waiting
      |> Enum.reverse()
      |> Enum.reduce({frames, %{state | waiting: []}}, fn {follower, id, out, err, exec}, {acc, st} ->
        {more, st} = attach(st, follower, id, out, err, exec)
        {acc ++ more, st}
      end)

    {:push, frames, state}
  end

  defp replied({:checkout, _held}, {:error, error}, state) do
    Logger.warning("Sandbox #{state.sandbox_id} could not check its task out: #{inspect(error)}")
    message = "Could not check the task out in its sandbox: #{error}"
    Enum.each(state.waiting, fn {follower, id, _out, _err, _exec} -> send(follower, {:runner_failed, id, message}) end)
    {:ok, %{state | failed: message, waiting: []}}
  end

  defp replied({from, ref}, result, state) do
    send(from, {ref, result})
    {:ok, state}
  end

  defp replied(nil, _result, state), do: {:ok, state}

  defp notify(state, id, message) do
    case Registry.lookup(Rail.Tools.FollowerRegistry, id) do
      [{pid, _value}] -> send(pid, message)
      [] -> :ok
    end

    {:ok, state}
  end

  defp forget(state, id) do
    {proc, procs} = Map.pop(state.procs, id)
    chans = if proc, do: Map.delete(state.chans, proc.ch), else: state.chans
    %{state | procs: procs, chans: chans, known: MapSet.delete(state.known, id)}
  end

  defp settled?(id) do
    not Repo.exists?(from p in OsProcess, where: p.id == ^id and p.status in [:starting, :running])
  end

  defp exit_code(%{"code" => code, "signal" => signal}) when code == -1 and is_binary(signal),
    do: Map.get(@signals, signal, -1)

  defp exit_code(%{"code" => code}), do: code

  defp drain(chan, ch, state) do
    room = max(@window - (chan.sent - chan.acked), 0)
    size = min(room, byte_size(chan.queue))
    <<sending::binary-size(^size), rest::binary>> = chan.queue
    frames = chunks(ch, chan.sent, sending)
    chan = %{chan | queue: rest, sent: chan.sent + size}

    cond do
      chan.exit == :eof and rest == "" ->
        eof = json(%{t: "eof", ch: ch, stream: 0})
        {:push, Enum.concat(frames, [eof]), put_chan(state, ch, %{chan | exit: :sent})}

      chan.exit == :sent ->
        {:push, frames, put_chan(state, ch, chan)}

      chan.exit != nil and rest == "" ->
        close = json(if(chan.exit == :ok, do: %{t: "close", ch: ch}, else: %{t: "close", ch: ch, code: chan.exit}))
        frames = unanswered(chan, ch) ++ frames
        {:push, Enum.reverse([close | Enum.reverse(frames)]), %{state | chans: Map.delete(state.chans, ch)}}

      true ->
        {:push, frames, put_chan(state, ch, chan)}
    end
  end

  defp unanswered(%{port: _port, service: service, sent: 0, exit: code}, ch) when is_integer(code) and code != 0,
    do: chunks(ch, 0, err_pkt("Rail's #{service} on the task's repository exited with #{code} before answering."))

  defp unanswered(_chan, _ch), do: []

  defp err_pkt(text) do
    line = "ERR " <> String.slice(text, 0, 1_000) <> "\n"
    Base.encode16(<<byte_size(line) + 4::16>>, case: :lower) <> line
  end

  defp chunks(_ch, _offset, ""), do: []

  defp chunks(ch, offset, bytes) do
    size = min(byte_size(bytes), @max_payload)
    <<payload::binary-size(^size), rest::binary>> = bytes
    [{:binary, <<ch::32, 0::8, offset::64, payload::binary>>} | chunks(ch, offset + size, rest)]
  end

  defp put_chan(state, ch, chan), do: %{state | chans: Map.put(state.chans, ch, chan)}

  defp push_commands(bytes), do: push_commands(bytes, bytes, [])

  defp push_commands(<<"0000", _rest::binary>>, all, updates), do: {:ok, Enum.reverse(updates), all}

  defp push_commands(<<hex::binary-size(4), rest::binary>>, all, updates) do
    with {length, ""} when length > 4 <- Integer.parse(hex, 16),
         body = length - 4,
         <<line::binary-size(^body), more::binary>> <- rest do
      case line |> String.split("\0") |> hd() |> String.trim_trailing("\n") |> String.split(" ") do
        ["shallow", _oid] -> push_commands(more, all, updates)
        [old, new, ref] -> push_commands(more, all, [{old, new, ref} | updates])
        _other -> {:ok, [{"", "", "a malformed command"}], all}
      end
    else
      :error -> {:ok, [{"", "", "a malformed command"}], all}
      {_length, _rest} -> {:ok, [{"", "", "a malformed command"}], all}
      _short -> :more
    end
  end

  defp push_commands(_partial, _all, _updates), do: :more

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp start_exec(state, follower, id, ch, exec) do
    files =
      for file <- exec["files"] || [], do: %{path: file["path"], data: file_data(file), mode: file["mode"]}

    {stdin, exec} =
      case exec["stdin"] do
        data when is_binary(data) ->
          path = "/tmp/rail-stdin-#{id}"
          {[%{path: path, data: Base.decode64!(data), mode: 0o600}], Map.put(exec, "stdin_path", path)}

        _none ->
          {[], exec}
      end

    exec = exec |> Map.drop(["files", "stdin"]) |> Map.merge(%{"t" => "exec", "id" => id, "ch" => ch})

    case files ++ stdin do
      [] ->
        {[json(exec)], state}

      puts ->
        {:push, frames, state} = put(state, {:exec, follower, id, exec}, puts)
        {frames, state}
    end
  end

  defp file_data(%{"bytes" => bytes}), do: bytes
  defp file_data(%{"data" => data}), do: Base.decode64!(data)

  defp put(state, waiter, []) do
    settle_transfer(state, waiter, nil)
  end

  defp put(state, waiter, files) do
    ref = make_ref()
    state = %{state | transfers: Map.put(state.transfers, ref, %{waiter: waiter, pending: length(files), error: nil})}

    Enum.reduce(files, {:push, [], state}, fn %{path: path, data: data} = file, {:push, frames, st} ->
      ch = st.next_ch
      header = %{t: "put", ch: ch, path: path, mode: file[:mode] || 0o644, size: byte_size(data)}
      header = Map.put(header, :sha256, :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower))
      chan = %{put: ref, queue: data, sent: 0, acked: 0, exit: :eof}
      st = %{st | next_ch: ch + 2}
      {:push, more, st} = drain(chan, ch, put_chan(st, ch, chan))
      {:push, Enum.concat(frames, [json(header) | more]), st}
    end)
  end

  defp settle_put(state, ref, error) do
    case Map.fetch(state.transfers, ref) do
      {:ok, %{pending: 1} = transfer} ->
        state = %{state | transfers: Map.delete(state.transfers, ref)}
        settle_transfer(state, transfer.waiter, transfer.error || error)

      {:ok, transfer} ->
        transfers =
          Map.put(state.transfers, ref, %{transfer | pending: transfer.pending - 1, error: transfer.error || error})

        {:ok, %{state | transfers: transfers}}

      :error ->
        {:ok, state}
    end
  end

  defp settle_transfer(state, {:reply, from, ref}, error) do
    send(from, {ref, if(error, do: {:error, error}, else: :ok)})
    {:push, [], state}
  end

  defp settle_transfer(state, {:exec, _follower, id, exec}, nil) do
    if Map.has_key?(state.procs, id), do: {:push, [json(exec)], state}, else: {:push, [], state}
  end

  defp settle_transfer(state, {:exec, follower, id, _exec}, error) do
    send(follower, {:runner_failed, id, "Could not put the command's files in its sandbox: #{error}"})
    {:push, [], forget(state, id)}
  end

  defp renamed(:ok, _dest), do: :ok
  defp renamed({:error, reason}, dest), do: {:error, "#{dest}: #{:file.format_error(reason)}"}

  defp json(map), do: {:text, Jason.encode!(map)}
end
