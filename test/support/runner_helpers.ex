defmodule RailTest.RunnerHelpers do
  @moduledoc """
  Plays a sandbox's runner against `Rail.Tools.RunnerSocket`, calling its callbacks in the test process, which then
  stands for the connection, and reads back what it would have sent.
  """

  import Ecto.Query, only: [from: 2]
  import ExUnit.Assertions

  alias Rail.Tools.RunnerSocket
  alias Rail.Tools.Schemas.Sandbox

  @doc "Hands the socket a JSON control message from the runner."
  def runner_message(state, message), do: RunnerSocket.handle_in({Jason.encode!(message), opcode: :text}, state)

  @doc "Says hello with the processes the runner holds."
  def runner_hello(state, procs), do: runner_message(state, %{"t" => "hello", "runner" => "1.2.3", "procs" => procs})

  @doc ~s(Replies to call `id`, e.g. `%{"ok" => true, "result" => ...}`.)
  def runner_reply(state, id, reply), do: runner_message(state, Map.merge(reply, %{"t" => "reply", "id" => id}))

  @doc "Registers the test process as the connection, says hello holding `procs`, and has the checkout succeed."
  def runner_ready(state, procs) do
    {:ok, state} = RunnerSocket.init(state)
    {:push, _welcome, state} = runner_hello(state, procs)
    {:push, _frames, state} = runner_reply(state, "c1", %{"ok" => true, "result" => %{}})
    state
  end

  @doc "The control messages among `frames`, decoded."
  def runner_frames(frames), do: for({:text, json} <- frames, do: Jason.decode!(json))

  @doc "A git pkt-line holding `line`."
  def pkt_line(line), do: String.pad_leading(Integer.to_string(byte_size(line) + 4, 16), 4, "0") <> line

  @doc "The message of git's `ERR` pkt-line `pkt`, its length checked."
  def runner_git_error(<<size::binary-size(4), "ERR ", message::binary>> = pkt) do
    if String.to_integer(size, 16) != byte_size(pkt), do: raise(ArgumentError, "pkt-line length #{size} is wrong")
    String.trim_trailing(message, "\n")
  end

  @doc "What `Rail.Tools.SandboxProxy` sent for channel `ch`, up to and including its end."
  def proxy_answer(ch, acc \\ []) do
    receive do
      {:http_end, ^ch} = done -> Enum.reverse([done | acc])
      {:http_head, ^ch, _status, _headers} = message -> proxy_answer(ch, [message | acc])
      {:http_body, ^ch, _bytes} = message -> proxy_answer(ch, [message | acc])
    after
      1_000 -> flunk("no answer on #{ch}: #{inspect(Enum.reverse(acc))}")
    end
  end

  @doc "A request of the turn `proc` to Claude, as the runner opens its channel."
  def claude_open(proc, path, headers), do: %{"proc" => proc, "method" => "POST", "path" => path, "headers" => headers}

  @doc """
  The credentials of a login whose token is `token`, expiring at `expires_at` in ms, or never with nil, as the CLI
  writes them.
  """
  def claude_login(token, expires_at) do
    oauth = if expires_at, do: %{"accessToken" => token, "expiresAt" => expires_at}, else: %{"accessToken" => token}
    Jason.encode!(%{"claudeAiOauth" => oauth})
  end

  @doc """
  Follows process `id` on a real runner's connection `conn` to its exit, acking as it goes, and returns
  `{stdout, stderr, code}`.
  """
  def follow_to_exit(conn, id, out \\ "", err \\ "") do
    receive do
      {:runner_started, ^id, _pid} ->
        follow_to_exit(conn, id, out, err)

      {:runner_data, ^id, stream, offset, bytes} ->
        RunnerSocket.ack(conn, id, stream, offset + byte_size(bytes))
        if stream == 1, do: follow_to_exit(conn, id, out <> bytes, err), else: follow_to_exit(conn, id, out, err <> bytes)

      {:runner_exit, ^id, %{code: code}} ->
        {out, err, code}
    after
      60_000 -> flunk("no exit\n#{err}\n#{out}")
    end
  end

  @doc "Every `{:upstream, ...}` message the test process holds, oldest first."
  def upstream_requests(acc \\ []) do
    receive do
      {:upstream, method, path, headers, body} -> upstream_requests([{method, path, headers, body} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @doc """
  The running sandbox of task `task_id`, made when it has none: no pod is behind it, and a test plays its runner.
  """
  def running_sandbox(task_id) do
    case Rail.Repo.one(from s in Sandbox, where: s.task_id == ^task_id and s.status != :ended) do
      %Sandbox{} = sandbox ->
        sandbox

      nil ->
        id = UXID.generate!(prefix: "sbx")

        %Sandbox{id: id, task_id: task_id}
        |> Sandbox.changeset(%{status: :running, image: "rail-sandbox:test", volume: "rail-#{String.downcase(id)}"})
        |> Rail.Repo.insert!()
    end
  end

  @doc """
  Plays the runner of the pass sandbox whose pod is `pod`: registers as its connection, says it is ready, tells the
  test `{:pass_sandbox, sandbox}` and `{:exec, exec}`, and answers the exec with `answer.(follower, id)`. Started from
  the cluster's pod create, so it runs once the pod would.
  """
  def fake_pass_runner(pod, answer) do
    test = self()
    callers = [test | Process.get(:"$callers", [])]

    spawn(fn ->
      Process.put(:"$callers", callers)
      sandbox = wait_for_pod(pod)
      {:ok, _owner} = Registry.register(Rail.Tools.RunnerRegistry, sandbox.id, nil)
      sandbox |> Sandbox.changeset(%{status: :running}) |> Rail.Repo.update!()
      send(test, {:pass_sandbox, sandbox})

      receive do
        {:follow, follower, id, 0, 0, exec} ->
          send(test, {:exec, exec})
          answer.(follower, id)
          fake_pass_runner_after(test)
      end
    end)
  end

  @doc """
  Stubs the cluster for one pass's pod, `p-pass`, whose runner `fake_pass_runner/2` plays with `answer`, or which never
  connects when `answer` is nil. Tells the test `{:created, pod}` and `{:deleted, "p-pass"}`.
  """
  def stub_pass_pod(answer) do
    test = self()

    Req.Test.stub(Rail.Tools.Clients.Kube, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/api/v1/namespaces/" <> _pods} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:created, Jason.decode!(body)})
          if answer, do: fake_pass_runner("p-pass", answer)
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "p-pass"}})

        {"GET", "/api/v1/namespaces/" <> _pod} ->
          Req.Test.json(conn, %{"metadata" => %{"name" => "p-pass"}, "status" => %{"phase" => "Pending"}})

        {"DELETE", "/api/v1/namespaces/" <> _pod} ->
          send(test, {:deleted, "p-pass"})
          Req.Test.json(conn, %{})
      end
    end)
  end

  defp wait_for_pod(pod) do
    case Rail.Repo.get_by(Sandbox, container_id: pod) do
      %Sandbox{} = sandbox ->
        sandbox

      nil ->
        Process.sleep(10)
        wait_for_pod(pod)
    end
  end

  defp fake_pass_runner_after(test) do
    receive do
      message ->
        send(test, {:runner_got, message})
        fake_pass_runner_after(test)
    after
      5_000 -> :ok
    end
  end
end
