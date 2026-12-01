defmodule Rail.Tools.Actions.RunAgent do
  @moduledoc false

  import Rail.Tools.Utils.BackendEnv
  import Rail.Tools.Utils.Env
  import Rail.Tools.Utils.PickBackend
  import Rail.Tools.Utils.RejectToken

  alias Rail.Mcp
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.RunnerSocket
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.Sandbox

  # How the CLI's last stream-json line reports a token Claude would not take.
  @authentication_failed ~r/"error":\s*"authentication_failed"/
  @ready_poll_ms 200

  @doc """
  Runs `role`'s CLI with `argv` and waits for it, for work that has no run to
  follow, such as a triage pass. It runs on the account a new conversation of
  the role would, picked by the same rules, so a signed-out account never runs.
  A pass whose only accounts are signed out does not start, rather than wait.

  Takes `:env` (merged over the account's own), `:cd`, `:mounts`, `:timeout` and `:result_path`, where
  `submit_result` writes the result a pass hands in through Rail's MCP server. It runs in a pod of its own, on its
  project's image, whose runner reaches Rail only over its socket: `:cd` and `:mounts` are folders of its own memory,
  with what Rail has in them sent in as files, except the image's checkout of the default branch
  (`Rail.k8s/0`'s `seed_checkout`), which a pass that reads the code works in as it is. It holds no login.
  Returns `{:ok, output}`, `{:error, {:exit, code, output}}`, `{:error, :timeout}`,
  `{:error, {:waiting_for_usage, resets_at}}` when every account is used up,
  `{:error, :backend_signed_out}` when only signed-out accounts offer the model,
  an error sentence when none offers it, or
  `{:error, :dispatch_disabled}` under the same gate as `start_os_process/2`.
  """
  def run_agent(%Role{} = role, argv, opts) when is_list(argv) do
    if Application.get_env(:rail, :no_dispatch, false) do
      {:error, :dispatch_disabled}
    else
      case pick_backend(role.cli, role.model, nil) do
        {:ok, backend} -> run(role, backend, argv, opts)
        {:wait, resets_at} -> {:error, {:waiting_for_usage, resets_at}}
        {:held, _signed_out} -> {:error, :backend_signed_out}
        {:error, :no_account} -> {:error, Backend.no_account_error(role.model, role.name)}
      end
    end
  end

  defp run(%Role{} = role, %Backend{} = backend, argv, opts) do
    env = backend |> backend_env() |> Map.merge(pass_env(role, Keyword.get(opts, :env, %{}), opts[:result_path]))

    case execute(role, backend, argv, env, opts) do
      {output, 0} ->
        {:ok, output}

      {output, code} when is_integer(code) ->
        if output =~ @authentication_failed, do: reject_token(backend)
        {:error, {:exit, code, output}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A pass that hands its result in keeps the token its run carries, or gets one, good while this process waits on it.
  defp pass_env(%Role{} = role, env, result_path) when is_binary(result_path) do
    token = env["RAIL_MCP_TOKEN"] || elem(Mcp.issue_run_token(), 0)
    :ok = Mcp.register_pass(token, role, result_path)
    Map.put(env, "RAIL_MCP_TOKEN", token)
  end

  defp pass_env(%Role{}, env, nil), do: env

  # The pod's own PID namespace and no token of the cluster's keep Rail's processes and the cluster out of reach, and
  # the runner keeps everything else of Rail's: what the pass reads comes in over its socket, and its result goes out.
  defp execute(%Role{} = role, %Backend{} = backend, argv, env, opts) do
    cd = Keyword.fetch!(opts, :cd)
    timeout = Keyword.get(opts, :timeout, :infinity)
    checkout = Rail.k8s().seed_checkout
    writable = Enum.uniq([cd | Keyword.get(opts, :mounts, [])]) -- [checkout]

    with nil <- Enum.find(writable, &(not File.dir?(&1))),
         {:ok, sandbox, token} <- insert(role, backend, env["RAIL_MCP_TOKEN"]) do
      try do
        requests = %{cpus: role.reserved_cpus, memory_gb: role.reserved_memory_gb}

        with {:ok, pod} <- KubeEngine.start_pass(sandbox, token, writable, requests),
             _recorded = Repo.update!(Sandbox.changeset(sandbox, %{container_id: pod})),
             {:ok, conn} <- ready(sandbox.id, System.monotonic_time(:millisecond) + Rail.pass_ready_ms()) do
          exec = exec(backend, argv, env, cd, checkout, writable, timeout)
          RunnerSocket.follow(conn, sandbox.id, self(), 0, 0, exec)
          collect(conn, sandbox.id, "", deadline(timeout))
        end
      after
        finish(sandbox.id)
      end
    else
      missing when is_binary(missing) -> {:error, {:bad_cwd, missing}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp insert(%Role{project_id: project_id}, %Backend{id: backend_id}, mcp_token) do
    case Repo.get!(Project, project_id) do
      %Project{sandbox_image: image} when is_binary(image) and image != "" ->
        token = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

        %Sandbox{project_id: project_id, backend_id: backend_id}
        |> Sandbox.pass_changeset(%{
          image: image,
          status: :starting,
          token_hash: :crypto.hash(:sha256, token),
          mcp_token_hash: mcp_token && :crypto.hash(:sha256, mcp_token),
          started_at: DateTime.utc_now()
        })
        |> Repo.insert!()
        |> then(&{:ok, &1, token})

      %Project{name: name} ->
        {:error, "#{name} has no sandbox image, so no pass can run for it. Set one under Settings › Projects."}
    end
  end

  defp exec(%Backend{} = backend, argv, env, cd, checkout, writable, timeout) do
    # A container whose caller is gone stops on its own at the same limit.
    argv =
      if is_integer(timeout),
        do: ["timeout", "-k", "5", "#{div(timeout, 1000)}", backend.executable_path | argv],
        else: [backend.executable_path | argv]

    claude =
      Map.merge(env, %{
        "CLAUDE_CONFIG_DIR" => Backend.sandbox_config_dir(),
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC" => "1"
      })

    trusted = for path <- Enum.uniq([cd, checkout]), into: %{}, do: {path, %{"hasTrustDialogAccepted" => true}}

    config = Jason.encode!(%{"projects" => trusted})

    files =
      for dir <- writable,
          path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
          File.regular?(path),
          do: %{"path" => path, "data" => Base.encode64(File.read!(path)), "mode" => 0o644}

    %{
      "argv" => argv,
      "env" => env(claude),
      "cwd" => cd,
      "files" => [
        %{
          "path" => Path.join(Backend.sandbox_config_dir(), ".claude.json"),
          "data" => Base.encode64(config),
          "mode" => 0o600
        }
        | files
      ],
      "claude" => true,
      "stdin" => nil,
      "stderr" => "merge"
    }
  end

  # The runner says hello before anything runs; the cluster may take a while to find its pod room.
  defp ready(sandbox_id, deadline) do
    case {Repo.get!(Sandbox, sandbox_id), RunnerSocket.whereis(sandbox_id)} do
      {%Sandbox{status: :running}, conn} when is_pid(conn) ->
        {:ok, conn}

      _not_yet ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@ready_poll_ms)
          ready(sandbox_id, deadline)
        else
          {:error, "The pass's pod did not connect in time"}
        end
    end
  end

  defp deadline(:infinity), do: :infinity
  # The container's own `timeout` acts first; Rail stops waiting a little later, should it not.
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout + min(timeout, to_timeout(second: 10))

  # Everything the command wrote, both streams as one, once; a frame sent again after a reconnect counts once.
  defp collect(conn, id, output, deadline) do
    wait = if deadline == :infinity, do: :infinity, else: max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:runner_data, ^id, stream, offset, bytes} ->
        RunnerSocket.ack(conn, id, stream, offset + byte_size(bytes))
        seen = byte_size(output)

        new =
          if offset + byte_size(bytes) > seen,
            do: binary_part(bytes, seen - offset, offset + byte_size(bytes) - seen),
            else: ""

        collect(conn, id, output <> new, deadline)

      {:runner_started, ^id, _pid} ->
        collect(conn, id, output, deadline)

      {:runner_exit, ^id, %{code: code}} ->
        RunnerSocket.done(conn, id)
        {output, code}

      {:runner_down, ^id} ->
        {:error, "The pass's sandbox lost its connection to Rail"}

      {:runner_failed, ^id, error} ->
        {:error, error}
    after
      wait ->
        RunnerSocket.signal(id, id, "KILL")
        {:error, :timeout}
    end
  end

  # A pass's sandbox lasts its one run.
  defp finish(sandbox_id) do
    sandbox = Repo.get!(Sandbox, sandbox_id)
    _deleted = KubeEngine.stop(sandbox)

    sandbox
    |> Sandbox.changeset(%{status: :ended, container_id: nil, token_hash: nil, ended_at: DateTime.utc_now()})
    |> Repo.update!()
  end
end
