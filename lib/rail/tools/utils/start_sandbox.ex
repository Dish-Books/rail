defmodule Rail.Tools.Utils.StartSandbox do
  @moduledoc false

  import Ecto.Query
  import Rail.Tools.Utils.RunnerArchive

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.HostSocket
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxHost
  alias Rail.Types.Cpus

  @gib 1024 ** 3
  @runner "/opt/rail/rail-runner"
  @seed_poll_ms 500
  @postgres_poll_ms 250

  @doc """
  Makes sure `os_process`'s task has a container running on the disk of its sandbox for `os_process`'s platform, and
  returns `{:ok, sandbox}`, or `{:error, reason}` when none could be started. A task has a sandbox per host it needs:
  the one on the host admission placed it on, which offers its platform, else a new one there.

  A running container is used as it is, with its CPU shares raised to what its commands now reserve. A sandbox with no
  container gets one. It carries no account's login: Claude reaches its account through Rail's proxy, whatever account
  each turn is on. `os_process` carries its task down to the project. `capacity` carries the `host` admission placed
  it on, nil for Rail's own, where a task with no sandbox gets its first; a sandbox whose host was removed is ended and
  replaced the same way.
  """
  def start_sandbox(%OsProcess{task: %Task{} = task, platform: platform} = os_process, %{cpus: cpus} = capacity) do
    host = Map.get(capacity, :host)
    host_id = host && host.id
    sandboxes = Repo.all(from s in Sandbox, where: s.task_id == ^task.id and s.status != :ended, preload: :host)

    {sandbox, new?} =
      case {Enum.find(sandboxes, &(&1.host_id == host_id)), Enum.find(sandboxes, &Sandbox.hosts?(&1, platform))} do
        {%Sandbox{} = sandbox, _hosting} -> {sandbox, false}
        # Its disk went with its host; the checkout comes back from the task's repo.
        {nil, %Sandbox{host: %SandboxHost{removed_at: %DateTime{}}} = gone} -> {replace(gone, task, host, platform), true}
        {nil, _none} -> {insert(task, host, platform), true}
      end

    if Sandbox.live?(sandbox) do
      share(sandbox, os_process)
      {:ok, sandbox}
    else
      start(sandbox, os_process, cpus, new?)
    end
  end

  defp insert(%Task{project: %Project{} = project} = task, host, platform) do
    id = UXID.generate!(prefix: "sbx")

    attrs =
      case host do
        %SandboxHost{engine: :mac, id: host_id} ->
          %{engine: :mac, host_id: host_id}

        # The cluster pulls the project's image, or Rail's sandbox image as it is named there.
        %SandboxHost{engine: :k8s, id: host_id, k8s: k8s} ->
          %{engine: :k8s, host_id: host_id, image: project.sandbox_image || k8s.image, volume: KubeEngine.volume_name(id)}

        nil ->
          %{engine: :docker, image: project.sandbox_image || Rail.sandbox_image(), volume: "rail-#{id}"}
      end

    %Sandbox{id: id, task_id: task.id}
    |> Sandbox.changeset(Map.merge(attrs, %{status: :stopped, platform: platform}))
    |> Repo.insert!()
    |> Repo.preload(:host)
  end

  # A removed k8s host's cluster is still there, so its claims are deleted rather than left behind.
  defp replace(%Sandbox{} = gone, %Task{} = task, host, platform) do
    if gone.engine == :k8s, do: KubeEngine.end_disk(gone)

    gone
    |> Sandbox.changeset(%{status: :ended, container_id: nil, token_hash: nil, ended_at: DateTime.utc_now()})
    |> Repo.update!()

    insert(task, host, platform)
  end

  # A Mac sandbox is a macOS user of its own that the host's rail-host makes once and starts the runner as, with the
  # env every platform it runs adds, such as DEVELOPER_DIR and ANDROID_HOME.
  defp start(
         %Sandbox{engine: :mac} = sandbox,
         %OsProcess{task: %Task{project: %Project{} = project} = task},
         _cpus,
         _new?
       ) do
    token = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    create = %{sandbox: sandbox.id, path: task.worktree_path, scratch: task.scratch_path, project: task.project_id}

    env =
      for platform <- sandbox.host.platforms,
          reduce: %{},
          do: (env -> Map.merge(env, Project.platform_settings(project, platform).env))

    with {:ok, %{"home" => home}} <- HostSocket.call(sandbox.host_id, "create", create),
         {:ok, _started} <- HostSocket.call(sandbox.host_id, "start", %{sandbox: sandbox.id, token: token, env: env}) do
      sandbox
      |> Sandbox.changeset(%{
        status: :starting,
        volume: home,
        token_hash: :crypto.hash(:sha256, token),
        started_at: DateTime.utc_now(),
        connected_at: nil,
        ready_at: nil,
        stopped_at: nil
      })
      |> Repo.update()
    end
  end

  # A k8s sandbox is a pod on claims of its own, whose runner dials Rail's private address. Its checkout comes from
  # the task's repo, as a new disk's on any host does; nothing of Rail's disk is copied in.
  defp start(%Sandbox{engine: :k8s} = sandbox, %OsProcess{task: %Task{} = task} = os_process, _cpus, _new?) do
    token = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

    with {:ok, pod} <- KubeEngine.start(sandbox, task, token, os_process.reserved_memory_gb) do
      sandbox
      |> Sandbox.changeset(%{
        status: :starting,
        container_id: pod,
        token_hash: :crypto.hash(:sha256, token),
        started_at: DateTime.utc_now(),
        connected_at: nil,
        ready_at: nil,
        stopped_at: nil
      })
      |> Repo.update()
    end
  end

  defp start(%Sandbox{} = sandbox, %OsProcess{task: %Task{} = task} = os_process, cpus, new?) do
    token = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    File.mkdir_p!(task.scratch_path)

    with {:ok, tar} <- runner_archive(),
         {:ok, _volume} <- Docker.create_volume(sandbox.volume, sandbox.id),
         :ok <- if(new?, do: seed(sandbox, task), else: :ok),
         :ok <- scratch(sandbox, task),
         body = body(sandbox, os_process, task, token, cpus),
         {:ok, %{"Id" => id}} <- Docker.create_sandbox_container(sandbox.id, body),
         {:ok, _started} <- put_and_start(id, tar),
         :ok <- postgres(sandbox, id) do
      sandbox
      |> Sandbox.changeset(%{
        status: :starting,
        container_id: id,
        token_hash: :crypto.hash(:sha256, token),
        started_at: DateTime.utc_now(),
        connected_at: nil,
        ready_at: nil,
        stopped_at: nil
      })
      |> Repo.update()
    end
  end

  defp body(%Sandbox{} = sandbox, %OsProcess{} = os_process, %Task{} = task, token, cpus) do
    toolchain =
      case {Rail.toolchain_volume(), Rail.mise_data_dir()} do
        {volume, dir} when is_binary(volume) and is_binary(dir) ->
          [%{"Type" => "volume", "Source" => volume, "Target" => dir, "ReadOnly" => true}]

        _none ->
          []
      end

    %{
      "Image" => sandbox.image,
      "Entrypoint" => [@runner],
      "Cmd" => [],
      "Env" => ["RAIL_SANDBOX_URL=#{Rail.sandbox_url()}", "RAIL_SANDBOX_TOKEN=#{token}"],
      "User" => "0:0",
      "HostConfig" => %{
        "NetworkMode" => Rail.sandbox_network().name,
        "Mounts" => [
          %{"Type" => "volume", "Source" => sandbox.volume, "Target" => task.worktree_path},
          %{"Type" => "volume", "Source" => Sandbox.scratch_volume(sandbox), "Target" => task.scratch_path}
          | toolchain
        ],
        "CpuShares" => round(os_process.reserved_cpus * 1024),
        "NanoCpus" => cpus * 1_000_000_000,
        "OomScoreAdj" => 500,
        "ShmSize" => Rail.sandbox_shm_size_gb() * @gib
      }
    }
  end

  # Each sandbox has a Postgres of its own on its loopback, where a project's config looks for one, its data on a disk
  # beside the checkout's. A sandbox's commands start only once it answers.
  defp postgres(%Sandbox{} = sandbox, container_id) do
    name = "rail-#{sandbox.id}-postgres"
    # One left from the sandbox's last container is in that container's namespace, which is gone.
    _removed = Docker.remove_container(name, force: true)

    body = %{
      "Image" => Rail.sandbox_postgres_image(),
      "Cmd" => ["postgres", "-c", "listen_addresses=localhost", "-c", "max_connections=200"],
      "Env" => ["POSTGRES_PASSWORD=postgres"],
      "HostConfig" => %{
        "NetworkMode" => "container:#{container_id}",
        "Mounts" => [
          %{"Type" => "volume", "Source" => Sandbox.postgres_volume(sandbox), "Target" => "/var/lib/postgresql/data"}
        ],
        "OomScoreAdj" => 500
      }
    }

    with {:ok, _volume} <- Docker.create_volume(Sandbox.postgres_volume(sandbox), sandbox.id),
         {:ok, %{"Id" => id}} <- Docker.create_sidecar(name, sandbox.id, body),
         {:ok, _started} <- Docker.start_container(id) do
      ready(id, System.monotonic_time(:millisecond) + Rail.sandbox_postgres_ready_ms())
    end
  end

  # The check runs as the exec's UID, which the image has no user for, so it names the role: without one, pg_isready
  # can't pick a default and answers "no attempt" forever.
  defp ready(id, deadline) do
    case Docker.exec_in_container(id, ["pg_isready", "-q", "-h", "127.0.0.1", "-U", "postgres"], %{}, "/") do
      {:ok, %{exit_code: 0}} ->
        :ok

      {:ok, %{exit_code: _starting}} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@postgres_poll_ms)
          ready(id, deadline)
        else
          {:error, "The sandbox's Postgres did not answer in time"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # CPU time is weighed, not capped: a busier container gets a larger share when every one wants more. A Mac runs one
  # sandbox at a time, which has the whole machine; a pod's requests are fixed once it runs, and its commands share
  # the node by what each asks.
  defp share(%Sandbox{engine: engine}, %OsProcess{}) when engine in [:mac, :k8s], do: :ok

  defp share(%Sandbox{id: id, container_id: container_id}, %OsProcess{id: os_process_id, reserved_cpus: cpus}) do
    others =
      Repo.one(
        from p in OsProcess,
          where: p.sandbox_id == ^id and p.status in [:starting, :running] and p.id != ^os_process_id,
          select: type(coalesce(sum(p.reserved_cpus), 0), Cpus)
      )

    _updated = Docker.update_container(container_id, %{"CpuShares" => round((others + cpus) * 1024)})
    :ok
  end

  defp put_and_start(id, tar) do
    with {:ok, _put} <- Docker.put_archive(id, "/", tar),
         {:ok, started} <- Docker.start_container(id) do
      {:ok, started}
    else
      {:error, reason} ->
        _removed = Docker.remove_container(id, force: true)
        {:error, reason}
    end
  end

  # A task from before sandboxes had disks of their own has its checkout on Rail's disk, which its first disk takes a
  # copy of, as files: no git of Rail's runs in it.
  defp seed(%Sandbox{volume: volume}, %Task{worktree_path: path}) do
    if File.dir?(Path.join(path, ".git")),
      do: copy_in(path, volume, ["cp", "-a", "/from/.", "/to/"], "checkout"),
      else: :ok
  end

  # A sandbox's scratch folder is a disk of its own, which starts as a copy of what Rail's scratch for the task holds,
  # for a task from before scratch folders stopped being shared, and belongs to the user commands run as.
  defp scratch(%Sandbox{} = sandbox, %Task{scratch_path: path}) do
    volume = Sandbox.scratch_volume(sandbox)

    case Docker.inspect_volume(volume) do
      {:ok, _volume} ->
        :ok

      {:error, {:docker_api_error, 404, _body}} ->
        with {:ok, _volume} <- Docker.create_volume(volume, sandbox.id),
             do: copy_in(path, volume, ["sh", "-c", "cp -a /from/. /to/ && chown 1000:1000 /to"], "scratch folder")

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp copy_in(from, volume, cmd, what) do
    body = %{
      "Image" => Rail.sandbox_image(),
      "Cmd" => cmd,
      "User" => "0:0",
      "HostConfig" => %{
        "Binds" => ["#{from}:/from:ro"],
        "Mounts" => [%{"Type" => "volume", "Source" => volume, "Target" => "/to"}]
      }
    }

    with {:ok, %{"Id" => id}} <- Docker.create_agent_container(body) do
      try do
        with {:ok, _started} <- Docker.start_container(id), do: copied(id, what)
      after
        _removed = Docker.remove_container(id, force: true)
      end
    end
  end

  defp copied(id, what) do
    case Docker.inspect_container(id) do
      {:ok, %{"State" => %{"Status" => "exited", "ExitCode" => 0}}} ->
        :ok

      {:ok, %{"State" => %{"Status" => "exited", "ExitCode" => code}}} ->
        {:error, "Copying the task's #{what} onto its sandbox's disk exited with #{code}"}

      {:ok, %{"State" => %{"Status" => _running}}} ->
        Process.sleep(@seed_poll_ms)
        copied(id, what)

      {:error, reason} ->
        {:error, reason}
    end
  end
end
