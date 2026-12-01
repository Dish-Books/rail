defmodule Rail.Tools.Utils.StartSandbox do
  @moduledoc false

  import Ecto.Query
  import Rail.Tools.Utils.LoadSandboxConfig
  import Rail.Tools.Utils.RunnerArchive

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxConfig
  alias Rail.Tools.Schemas.SandboxContainer
  alias Rail.Tools.Schemas.SandboxHost
  alias Rail.Types.Cpus

  @gib 1024 ** 3
  @runner "/opt/rail/rail-runner"
  @seed_poll_ms 500
  @ready_poll_ms 250
  @mac_start_timeout_ms to_timeout(minute: 15)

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
        %SandboxHost{engine: :mac, id: host_id} -> %{engine: :mac, host_id: host_id}
        nil -> %{engine: :docker, image: project.sandbox_image || Rail.sandbox_image(), volume: "rail-#{id}"}
      end

    %Sandbox{id: id, task_id: task.id}
    |> Sandbox.changeset(Map.merge(attrs, %{status: :stopped, platform: platform}))
    |> Repo.insert!()
    |> Repo.preload(:host)
  end

  defp replace(%Sandbox{} = gone, %Task{} = task, host, platform) do
    gone
    |> Sandbox.changeset(%{status: :ended, container_id: nil, token_hash: nil, ended_at: DateTime.utc_now()})
    |> Repo.update!()

    insert(task, host, platform)
  end

  # A Mac sandbox is a macOS user of its own that the host's rail-host makes once and starts the runner as, with the
  # env every platform it runs adds, such as DEVELOPER_DIR and ANDROID_HOME. Its project's containers run in the Mac's
  # Docker, which rail-host starts and waits on before the runner, so the start is given time to pull their images.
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

    with {:ok, %SandboxConfig{containers: containers}} <- load_sandbox_config(project),
         start = %{
           sandbox: sandbox.id,
           token: token,
           env: env,
           containers: Enum.map(containers, &SandboxContainer.to_host/1),
           ready_ms: Rail.sandbox_container_ready_ms()
         },
         {:ok, %{"home" => home}} <- HostSocket.call(sandbox.host_id, "create", create),
         {:ok, _started} <- HostSocket.call(sandbox.host_id, "start", start, @mac_start_timeout_ms) do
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

  defp start(%Sandbox{} = sandbox, %OsProcess{task: %Task{project: %Project{} = project} = task} = os_process, cpus, new?) do
    token = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    File.mkdir_p!(task.scratch_path)

    with {:ok, config} <- load_sandbox_config(project),
         {:ok, tar} <- runner_archive(),
         {:ok, _volume} <- Docker.create_volume(sandbox.volume, sandbox.id),
         :ok <- if(new?, do: seed(sandbox, task), else: :ok),
         :ok <- scratch(sandbox, task),
         body = body(sandbox, os_process, task, token, cpus),
         {:ok, %{"Id" => id}} <- Docker.create_sandbox_container(sandbox.id, body),
         {:ok, _started} <- put_and_start(id, tar),
         :ok <- containers(sandbox, config, id) do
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

  # The containers the project's .rail/sandbox.yml asks for, such as its Postgres, run beside the sandbox in its network
  # namespace, so on its loopback where a project's config looks, each path it keeps on a disk beside the checkout's.
  # All of them start, then the sandbox's commands wait until each with a check answers it.
  defp containers(%Sandbox{} = sandbox, %SandboxConfig{containers: containers}, container_id) do
    deadline = System.monotonic_time(:millisecond) + Rail.sandbox_container_ready_ms()

    with {:ok, started} <- start_each(sandbox, containers, container_id) do
      Enum.reduce_while(started, :ok, fn {container, id}, :ok ->
        case ready(container, id, deadline) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp start_each(sandbox, containers, container_id) do
    containers
    |> Enum.reduce_while({:ok, []}, fn container, {:ok, started} ->
      case start_container(sandbox, container, container_id) do
        {:ok, id} -> {:cont, {:ok, [{container, id} | started]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, started} -> {:ok, Enum.reverse(started)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp start_container(%Sandbox{} = sandbox, %SandboxContainer{name: name} = container, container_id) do
    sidecar = "rail-#{sandbox.id}-#{name}"
    # One left from the sandbox's last container is in that container's namespace, which is gone.
    _removed = Docker.remove_container(sidecar, force: true)
    volumes = Enum.map(container.volumes, &{Sandbox.container_volume(sandbox, name, &1), &1})
    body = sidecar_body(container, volumes, container_id)

    with :ok <- create_volumes(volumes, sandbox.id),
         {:ok, %{"Id" => id}} <- create_sidecar(sidecar, sandbox.id, body),
         {:ok, _started} <- Docker.start_container(id) do
      {:ok, id}
    end
  end

  # As in a pod: `command` replaces the entrypoint, and with no `args` the image's command goes too.
  defp sidecar_body(%SandboxContainer{} = container, volumes, container_id) do
    entrypoint =
      case container do
        %SandboxContainer{command: nil, args: nil} -> %{}
        %SandboxContainer{command: nil, args: args} -> %{"Cmd" => args}
        %SandboxContainer{command: command, args: args} -> %{"Entrypoint" => command, "Cmd" => args || []}
      end

    Map.merge(entrypoint, %{
      "Image" => container.image,
      "Env" => Enum.map(container.env, fn {key, value} -> "#{key}=#{value}" end),
      "HostConfig" => %{
        "NetworkMode" => "container:#{container_id}",
        "Mounts" => for({volume, path} <- volumes, do: %{"Type" => "volume", "Source" => volume, "Target" => path}),
        "OomScoreAdj" => 500
      }
    })
  end

  defp create_volumes(volumes, sandbox_id) do
    Enum.reduce_while(volumes, :ok, fn {volume, _path}, :ok ->
      case Docker.create_volume(volume, sandbox_id) do
        {:ok, _volume} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # Rail pulls an image the host does not have yet, once, the first time a sandbox asks for it.
  defp create_sidecar(name, sandbox_id, %{"Image" => image} = body) do
    case Docker.create_sidecar(name, sandbox_id, body) do
      {:error, {:docker_api_error, 404, _body}} ->
        with {:ok, _pulled} <- Docker.pull_image(image), do: Docker.create_sidecar(name, sandbox_id, body)

      created ->
        created
    end
  end

  defp ready(%SandboxContainer{ready: nil}, _id, _deadline), do: :ok

  # The check runs as the container's own user, as a pod's probe does.
  defp ready(%SandboxContainer{ready: check} = container, id, deadline) do
    case Docker.exec_in_container(id, check, %{}, "/", user: nil) do
      {:ok, %{exit_code: 0}} ->
        :ok

      {:ok, %{exit_code: _starting}} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@ready_poll_ms)
          ready(container, id, deadline)
        else
          {:error, "The sandbox's #{container.name} did not answer in time"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # CPU time is weighed, not capped: a busier container gets a larger share when every one wants more. A Mac runs one
  # sandbox at a time, which has the whole machine.
  defp share(%Sandbox{engine: :mac}, %OsProcess{}), do: :ok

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
