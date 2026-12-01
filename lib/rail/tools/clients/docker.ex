defmodule Rail.Tools.Clients.Docker do
  @moduledoc """
  The Docker Engine API, over the host's socket, for the containers Rail runs
  sandboxes in.

  It makes the call and hands back what Docker said: `{:ok, body}` for any 2xx or
  a 304 (already started, already stopped), `{:error, {:docker_api_error, status,
  body}}` for the rest, and `{:error, reason}` for a request that never got there.
  """

  @label "dev.railai.sandbox"
  @agent_label "dev.railai.agent"
  @task_sandbox_label "dev.railai.task-sandbox"
  @sidecar_label "dev.railai.sidecar"

  def config, do: Application.get_env(:rail, :docker, [])

  @doc "What the machine has: `NCPU`, `MemTotal` and the rest of `docker info`."
  def info, do: request(method: :get, url: "/info")

  @doc """
  Creates the container for OS process `os_process_id` from a create `body`,
  named after the process and labelled with it, so Rail can find it again.
  """
  def create_container(os_process_id, body) when is_map(body) do
    labels = Map.put(body["Labels"] || %{}, @label, os_process_id)

    request(
      method: :post,
      url: "/containers/create",
      params: [name: "rail-#{os_process_id}"],
      json: Map.put(body, "Labels", labels)
    )
  end

  @doc """
  Creates `name`, a container beside sandbox `sandbox_id`'s in its network namespace, such as its browser or its
  Postgres, labelled after the sandbox so it is removed with it.
  """
  def create_sidecar(name, sandbox_id, body) when is_map(body) do
    labels = Map.put(body["Labels"] || %{}, @sidecar_label, sandbox_id)
    request(method: :post, url: "/containers/create", params: [name: name], json: Map.put(body, "Labels", labels))
  end

  @doc "The label a sandbox's sidecars carry: the sandbox's id."
  def sidecar_label, do: @sidecar_label

  @doc """
  Removes every sidecar of sandbox `sandbox_id`, its browser and each container its project asks for, whatever their
  names, and returns `:ok`. A Docker that cannot list them removes none.
  """
  def remove_sidecars(sandbox_id) do
    with {:ok, sidecars} <- list_containers("#{@sidecar_label}=#{sandbox_id}") do
      for %{"Id" => id} <- sidecars, do: remove_container(id, force: true)
    end

    :ok
  end

  @doc """
  Removes every volume of sandbox `sandbox_id`: its checkout's, its scratch folder's and each its containers keep, and
  returns `:ok`. A Docker that cannot list them removes none.
  """
  def remove_sandbox_volumes(sandbox_id) do
    with {:ok, %{"Volumes" => volumes}} when is_list(volumes) <- list_volumes("#{@task_sandbox_label}=#{sandbox_id}") do
      for %{"Name" => name} <- volumes, do: remove_volume(name)
    end

    :ok
  end

  @doc """
  Creates the container an agent pass runs in, named and labelled as one, so Rail can find it and nothing that sweeps
  settled sandboxes mistakes it for one.
  """
  def create_agent_container(body) when is_map(body) do
    labels = Map.put(body["Labels"] || %{}, @agent_label, "true")

    request(
      method: :post,
      url: "/containers/create",
      params: [name: "rail-agent-#{UXID.generate!(prefix: "pass")}"],
      json: Map.put(body, "Labels", labels)
    )
  end

  @doc """
  Creates the container a task's sandbox `sandbox_id` runs in now, named and labelled after the sandbox, so Rail finds
  it again and nothing that sweeps a process's own containers takes it for one.
  """
  def create_sandbox_container(sandbox_id, body) when is_map(body) do
    labels = Map.put(body["Labels"] || %{}, @task_sandbox_label, sandbox_id)

    request(
      method: :post,
      url: "/containers/create",
      params: [name: "rail-#{sandbox_id}"],
      json: Map.put(body, "Labels", labels)
    )
  end

  @doc "Creates the named volume a task's sandbox keeps its disk on, labelled after the sandbox."
  def create_volume(name, sandbox_id) do
    request(
      method: :post,
      url: "/volumes/create",
      json: %{"Name" => name, "Labels" => %{@task_sandbox_label => sandbox_id}}
    )
  end

  def remove_volume(name), do: request(method: :delete, url: "/volumes/#{name}")

  @doc """
  Pulls `image` from its registry, `latest` when it names no tag or digest, and returns `{:ok, image}`, or
  `{:error, {:docker_pull_failed, image, message}}` when Docker says it could not. Docker pulls with no login of its
  own, so a private image must already be on the host.
  """
  def pull_image(image) when is_binary(image) do
    tag = if tagged?(image), do: [], else: [tag: "latest"]

    # Docker answers 200 and writes progress as it goes, one JSON object a line; a failure is a line with an error.
    with {:ok, body} <-
           request(
             method: :post,
             url: "/images/create",
             params: [fromImage: image] ++ tag,
             decode_body: false,
             receive_timeout: to_timeout(minute: 10)
           ) do
      case body |> String.split("\n", trim: true) |> Enum.find_value(&pull_error/1) do
        message when is_binary(message) -> {:error, {:docker_pull_failed, image, message}}
        nil -> {:ok, image}
      end
    end
  end

  @doc "Every volume carrying `label`, a key or `key=value`, under `Volumes`."
  def list_volumes(label) do
    request(method: :get, url: "/volumes", params: [filters: Jason.encode!(%{label: [label]})])
  end

  @doc "A network, or `{:error, {:docker_api_error, 404, body}}` when there is none."
  def inspect_network(name), do: request(method: :get, url: "/networks/#{name}")

  @doc "Creates a network from a create `body`."
  def create_network(body) when is_map(body), do: request(method: :post, url: "/networks/create", json: body)

  @doc "A named volume, or `{:error, {:docker_api_error, 404, body}}` when there is none."
  def inspect_volume(name), do: request(method: :get, url: "/volumes/#{name}")

  @doc "Unpacks the tar archive `tar` into `path` in container `id`, which must exist and may not yet be started."
  def put_archive(id, path, tar) when is_binary(tar) do
    request(
      method: :put,
      url: "/containers/#{id}/archive",
      params: [path: path],
      headers: [{"content-type", "application/x-tar"}],
      body: tar
    )
  end

  @doc "Changes what a running container may use, such as its `CpuShares`."
  def update_container(id, body) when is_map(body),
    do: request(method: :post, url: "/containers/#{id}/update", json: body)

  def start_container(id), do: request(method: :post, url: "/containers/#{id}/start")

  @doc "Stops a container, giving it `timeout_seconds` after SIGTERM before SIGKILL."
  def stop_container(id, timeout_seconds) when is_integer(timeout_seconds) do
    request(method: :post, url: "/containers/#{id}/stop", params: [t: timeout_seconds])
  end

  def inspect_container(id), do: request(method: :get, url: "/containers/#{id}/json")

  @doc "One reading of a container's CPU and memory, rather than a stream of them."
  def stats(id), do: request(method: :get, url: "/containers/#{id}/stats", params: [stream: false])

  @doc "A container's processes, each `[pid, ppid, rss in KB, command]`, under `Processes`."
  def top(id), do: request(method: :get, url: "/containers/#{id}/top", params: [ps_args: "-eo pid,ppid,rss,comm"])

  @doc """
  Removes a container. `force: true` kills it first if it is still running, which
  Docker otherwise refuses to remove.
  """
  def remove_container(id, opts \\ []) do
    request(method: :delete, url: "/containers/#{id}", params: Keyword.take(opts, [:force]))
  end

  @doc "Every container carrying `label`, a key or `key=value`, running or exited."
  def list_containers(label) do
    request(method: :get, url: "/containers/json", params: [all: true, filters: Jason.encode!(%{label: [label]})])
  end

  @doc """
  Runs `command`, an argv, inside the running container `id` as the sandbox's
  user, from `working_dir` with `env` added to the container's own, and returns
  `{:ok, %{output:, exit_code:}}`, stdout and stderr interleaved as written.
  `user: nil` runs it as the container's own user instead.
  """
  def exec_in_container(id, command, env, working_dir, opts \\ []) when is_list(command) and is_map(env) do
    # Docker runs an exec with no `User` as the container's own.
    user = Keyword.get(opts, :user, "1000:1000")

    body =
      Map.merge(if(is_binary(user), do: %{"User" => user}, else: %{}), %{
        "Cmd" => command,
        "Env" => Enum.map(env, fn {key, value} -> "#{key}=#{value}" end),
        "WorkingDir" => working_dir,
        "AttachStdout" => true,
        "AttachStderr" => true
      })

    # The caller bounds how long a command may take, so the stream is waited on for as long as it runs.
    with {:ok, %{"Id" => exec}} <- request(method: :post, url: "/containers/#{id}/exec", json: body),
         {:ok, stream} <-
           request(
             method: :post,
             url: "/exec/#{exec}/start",
             json: %{Detach: false, Tty: false},
             receive_timeout: :infinity
           ),
         {:ok, %{"ExitCode" => exit_code}} <- request(method: :get, url: "/exec/#{exec}/json") do
      {:ok, %{output: demultiplex(stream, []), exit_code: exit_code}}
    end
  end

  # Without a TTY Docker frames each write with its stream and length.
  defp demultiplex(<<_stream, 0, 0, 0, size::32, payload::binary-size(size), rest::binary>>, acc),
    do: demultiplex(rest, [acc, payload])

  defp demultiplex(_end_or_partial, acc), do: IO.iodata_to_binary(acc)

  defp tagged?(image), do: String.contains?(image, "@") or image |> Path.basename() |> String.contains?(":")

  defp pull_error(line) do
    case Jason.decode(line) do
      {:ok, %{"error" => message}} -> message
      _progress -> nil
    end
  end

  defp request(options) do
    [base_url: "http://docker", unix_socket: Keyword.get(config(), :socket_path, "/var/run/docker.sock")]
    |> Req.new()
    |> Req.merge(Keyword.get(config(), :req_options, []))
    |> Req.request(options)
    |> case do
      {:ok, %{status: status, body: body}} when status in 200..299 or status == 304 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:docker_api_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end
end
