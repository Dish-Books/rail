defmodule Rail.Tools.KubeEngine do
  @moduledoc """
  The k8s engine: a task's sandbox on a k8s host, driven through the API of the cluster Rail runs in
  (docs/k8s-host.md).

  - **Its disk** is two PersistentVolumeClaims in the host's namespace, `<volume>` for the checkout (and, beside it,
    its Postgres's data) and `<volume>-scratch` for the scratch folder, kept between pods.
  - **Its compute** is a pod running `rail-runner` in the project's image, or Rail's sandbox image, with the runner
    copied in by an init container. Its own Postgres runs beside it, on the pod's loopback, and Rail waits for it to
    answer before the sandbox is used. A browser, once an agent asks for one, joins the pod as an ephemeral container.
  - **Stopping** deletes the pod and keeps the claims; **ending** deletes the claims too.
  - **What is running** is the namespace's pods carrying the sandbox label; **capacity** is what the host's node pool
    allocates.

  Rail never execs into a pod: everything after the runner's hello goes over its socket, as on every host.
  """

  import Ecto.Query

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools.Clients.Kube
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxHost
  alias Rail.Tools.Schemas.SandboxHostK8s

  require Logger

  @label "railai.dev/sandbox"
  @managed_by {"app.kubernetes.io/managed-by", "rail"}
  @runner_dir "/opt/rail"
  @uid 1000
  @stop_grace_seconds 10
  @poll_ms 500
  # How long what the host reported stands before Rail asks the cluster again.
  @fresh_seconds 30
  # A pod asks for little CPU and sets no CPU limit, so the scheduler never holds a sandbox back for what Rail's own line
  # already reserves, and a pod uses whatever CPU the others on its node leave idle, as a Docker host's CpuShares let a
  # container. Memory can't be shared that way, so its runner asks for what it will use (`runner_memory/2`).
  @runner_cpu "250m"
  @postgres_requests %{"cpu" => "100m", "memory" => "256Mi"}
  @stuck [
    "ImagePullBackOff",
    "ErrImageNeverPull",
    "InvalidImageName",
    "CreateContainerConfigError",
    "CreateContainerError"
  ]

  @doc "The name a sandbox's pod and checkout claim are made from: the API takes only lowercase names."
  def volume_name(sandbox_id), do: "rail-" <> (sandbox_id |> String.downcase() |> String.replace("_", "-"))

  @doc """
  Makes `sandbox`'s claims if it has none, and starts a pod on them whose runner dials Rail with `token`, asking for
  the host's memory per sandbox or `reserved_memory_gb`, the first command's, when that is more. Returns
  `{:ok, pod_name}` once its Postgres answers, or `{:error, reason}` with no pod left behind. `sandbox` carries its
  host.
  """
  def start(
        %Sandbox{host: %SandboxHost{k8s: %SandboxHostK8s{} = k8s}} = sandbox,
        %Task{} = task,
        token,
        reserved_memory_gb
      ) do
    with :ok <- claim(k8s, sandbox.volume, k8s.disk_gb, sandbox.id),
         :ok <- claim(k8s, Sandbox.scratch_volume(sandbox), k8s.scratch_gb, sandbox.id),
         {:ok, %{"metadata" => %{"name" => name}}} <-
           Kube.create_pod(k8s.namespace, pod(sandbox, k8s, task, token, reserved_memory_gb)) do
      case await(k8s, name, System.monotonic_time(:millisecond) + Rail.k8s_ready_ms()) do
        :ok ->
          {:ok, name}

        {:error, reason} ->
          _deleted = delete_pod(k8s, name)
          {:error, reason}
      end
    end
  end

  @doc "Deletes `sandbox`'s pod, giving its runner time to stop its commands, and keeps its claims."
  def stop(%Sandbox{container_id: name} = sandbox) when is_binary(name) do
    %Sandbox{host: %SandboxHost{k8s: k8s}} = Repo.preload(sandbox, :host)
    delete_pod(k8s, name)
  end

  @doc "Deletes `sandbox`'s pod, if it has one, and both its claims, whose disks go once the pod is gone."
  def end_disk(%Sandbox{} = sandbox) do
    %Sandbox{host: %SandboxHost{k8s: k8s}} = sandbox = Repo.preload(sandbox, :host)
    if is_binary(sandbox.container_id), do: delete_pod(k8s, sandbox.container_id)

    for name <- [sandbox.volume, Sandbox.scratch_volume(sandbox)] do
      case Kube.delete_pvc(k8s.namespace, name) do
        {:ok, _deleting} -> :ok
        {:error, {:kube_api_error, 404, _body}} -> :ok
        {:error, reason} -> Logger.warning("Could not delete claim #{name}: #{inspect(reason)}")
      end
    end

    :ok
  end

  @doc "The sandbox pods in `host`'s namespace: `{:ok, pods}`, or `{:error, reason}` when the cluster can't say."
  def pods(%SandboxHost{k8s: k8s}) do
    with {:ok, %{"items" => items}} <- Kube.list_pods(k8s.namespace, @label), do: {:ok, items}
  end

  @doc "Whether a pod's runner is running, so its sandbox still has compute."
  def running?(%{"status" => %{"phase" => "Running"} = status}) do
    Enum.any?(status["containerStatuses"] || [], &match?(%{"name" => "runner", "state" => %{"running" => _}}, &1))
  end

  def running?(_pod), do: false

  @doc "Deletes a pod by its name on `host`, as reconciling does for one no sandbox owns."
  def delete(%SandboxHost{k8s: k8s}, name), do: delete_pod(k8s, name)

  @doc """
  What `host`'s node pool has for sandboxes, as `{:ok, host}` with its `reported` `cpus`, `memory_gb`, `nodes` and
  `version`: the allocatable CPUs and memory of its Ready, schedulable nodes, and the cluster's version. Asked of the
  cluster at most every 30 seconds, whatever it said, so admission never waits on a cluster that is down more than
  that: the answer is kept on the host's row, as a Mac's report is, with when it last answered. `{:error, why}` when
  it does not, `why` said for a person; what it last reported stays, for what a command could fit on once it is back.
  """
  def capacity(%SandboxHost{k8s: k8s} = host, now \\ DateTime.utc_now()) do
    case checked(host, now) do
      :stale ->
        with {:ok, %{} = version} <- Kube.version(),
             {:ok, %{"items" => nodes}} <- Kube.list_nodes(SandboxHostK8s.label_selector(k8s)) do
          ready = Enum.filter(nodes, &schedulable?/1)

          reported = %{
            "cpus" => ready |> Enum.map(&quantity(&1["status"]["allocatable"]["cpu"])) |> Enum.sum() |> floor(),
            "memory_gb" => ready |> Enum.map(&quantity(&1["status"]["allocatable"]["memory"])) |> Enum.sum() |> div_gib(),
            "nodes" => length(ready),
            "version" => version["gitVersion"]
          }

          {:ok, record(host, reported, now)}
        else
          {:error, reason} -> {:error, record_error(host, describe(reason), now)}
        end

      checked ->
        checked
    end
  end

  @doc "Why the cluster did not answer, as a person reads it."
  def describe({:kube_api_error, status, %{"message" => message}}), do: "#{status}: #{message}"
  def describe({:kube_api_error, status, _body}), do: "The cluster answered #{status}"
  def describe(:not_in_cluster), do: "Rail isn't running in a cluster"
  def describe(:goth_disabled), do: "Goth is off, so Rail has no Google identity to reach the cluster as"
  def describe({:goth_unavailable, reason}), do: "No Google token from Goth: #{inspect(reason)}"
  def describe(%{__exception__: true} = exception), do: Exception.message(exception)
  def describe(other), do: inspect(other)

  @doc """
  Makes sure `sandbox`'s pod has a browser running `command`, adding one as an ephemeral container when it has none
  or its last one exited, unless `start?` is false: then `{:error, :down}`. Returns `:ok` once the pod has one that is
  running or on its way; Chrome answering is the caller's to wait for.
  """
  def browser(%Sandbox{container_id: name} = sandbox, %Task{scratch_path: scratch}, start?, command) do
    %Sandbox{host: %SandboxHost{k8s: k8s}} = Repo.preload(sandbox, :host)

    with {:ok, pod} <- Kube.get_pod(k8s.namespace, name) do
      names = for %{"name" => "browser" <> _rest = name} <- pod["spec"]["ephemeralContainers"] || [], do: name
      states = Map.new(pod["status"]["ephemeralContainerStatuses"] || [], &{&1["name"], &1["state"]})
      latest = List.last(names)

      case {latest, latest && states[latest]} do
        {nil, _state} when start? ->
          add_browser(k8s, name, "browser", command, scratch)

        {nil, _state} ->
          {:error, :down}

        {_latest, %{"terminated" => _how}} when start? ->
          add_browser(k8s, name, "browser-#{length(names) + 1}", command, scratch)

        {_latest, %{"terminated" => _how}} ->
          {:error, :down}

        # Running, or still being pulled and started.
        {_latest, _running_or_coming} ->
          :ok
      end
    end
  end

  @suffixes [
    {"Ki", 1024},
    {"Mi", 1024 ** 2},
    {"Gi", 1024 ** 3},
    {"Ti", 1024 ** 4},
    {"m", 0.001},
    {"k", 1000},
    {"M", 1000 ** 2},
    {"G", 1000 ** 3},
    {"T", 1000 ** 4}
  ]

  @doc false
  # A resource quantity, such as "3920m" CPUs or "16365596Ki" of memory, as a number.
  def quantity(nil), do: 0

  def quantity(text) when is_binary(text) do
    {number, multiplier} =
      Enum.find_value(@suffixes, {text, 1}, fn {suffix, multiplier} ->
        if String.ends_with?(text, suffix), do: {String.trim_trailing(text, suffix), multiplier}
      end)

    case Float.parse(number) do
      {value, ""} -> value * multiplier
      _malformed -> 0
    end
  end

  defp add_browser(%SandboxHostK8s{} = k8s, pod_name, container_name, command, scratch) do
    container = %{
      "name" => container_name,
      "image" => k8s.image,
      "command" => command,
      "securityContext" => restricted(),
      "volumeMounts" => [
        %{"name" => "scratch", "mountPath" => scratch, "readOnly" => true},
        %{"name" => "shm", "mountPath" => "/dev/shm"}
      ]
    }

    with {:ok, _pod} <- Kube.add_ephemeral_container(k8s.namespace, pod_name, container), do: :ok
  end

  defp claim(%SandboxHostK8s{} = k8s, name, gb, sandbox_id) do
    spec =
      Map.merge(
        %{"accessModes" => ["ReadWriteOnce"], "resources" => %{"requests" => %{"storage" => "#{gb}Gi"}}},
        if(k8s.storage_class, do: %{"storageClassName" => k8s.storage_class}, else: %{})
      )

    body = %{
      "apiVersion" => "v1",
      "kind" => "PersistentVolumeClaim",
      "metadata" => %{"name" => name, "labels" => labels(sandbox_id)},
      "spec" => spec
    }

    case Kube.create_pvc(k8s.namespace, body) do
      {:ok, _claim} -> :ok
      {:error, {:kube_api_error, 409, _body}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # The runner runs as the image's user 1000, never root, with no service account token and nothing to escalate to:
  # it has no root to drop from, so it runs every command as itself. The checkout claim holds the checkout and the
  # Postgres's data side by side, each a folder the init container makes as that user.
  defp pod(%Sandbox{} = sandbox, %SandboxHostK8s{} = k8s, %Task{} = task, token, reserved_memory_gb) do
    memory = max(k8s.memory_gb, reserved_memory_gb || 0)

    disk = fn sub_path, path -> %{"name" => "disk", "mountPath" => path, "subPath" => sub_path} end

    %{
      "apiVersion" => "v1",
      "kind" => "Pod",
      "metadata" => %{"generateName" => "#{sandbox.volume}-", "labels" => labels(sandbox.id)},
      "spec" => %{
        "restartPolicy" => "Never",
        "automountServiceAccountToken" => false,
        "enableServiceLinks" => false,
        "terminationGracePeriodSeconds" => @stop_grace_seconds,
        "nodeSelector" => SandboxHostK8s.node_selector(k8s),
        "tolerations" => SandboxHostK8s.tolerations(k8s),
        "securityContext" => %{
          "runAsNonRoot" => true,
          "runAsUser" => @uid,
          "runAsGroup" => @uid,
          "fsGroup" => @uid,
          "fsGroupChangePolicy" => "OnRootMismatch",
          "seccompProfile" => %{"type" => "RuntimeDefault"}
        },
        "initContainers" => [
          %{
            "name" => "rail-runner",
            "image" => k8s.runner_image,
            "command" => [
              "sh",
              "-c",
              "cp /rail-runner #{@runner_dir}/rail-runner && chmod 755 #{@runner_dir}/rail-runner && " <>
                "mkdir -p /disk/checkout /disk/postgres"
            ],
            "securityContext" => restricted(),
            "volumeMounts" => [
              %{"name" => "rail", "mountPath" => @runner_dir},
              %{"name" => "disk", "mountPath" => "/disk"}
            ]
          }
        ],
        "containers" => [
          %{
            "name" => "runner",
            "image" => sandbox.image,
            "command" => ["#{@runner_dir}/rail-runner"],
            "args" => [],
            "env" => [
              %{"name" => "RAIL_SANDBOX_URL", "value" => k8s.sandbox_url},
              %{"name" => "RAIL_SANDBOX_TOKEN", "value" => token},
              %{"name" => "RAIL_RUNNER_STATE", "value" => "#{@runner_dir}/state"}
            ],
            "resources" => %{"requests" => %{"cpu" => @runner_cpu, "memory" => "#{memory}Gi"}},
            "securityContext" => restricted(),
            "volumeMounts" => [
              disk.("checkout", task.worktree_path),
              %{"name" => "scratch", "mountPath" => task.scratch_path},
              %{"name" => "rail", "mountPath" => @runner_dir},
              %{"name" => "shm", "mountPath" => "/dev/shm"}
            ]
          },
          %{
            "name" => "postgres",
            "image" => Rail.sandbox_postgres_image(),
            "args" => ["postgres", "-c", "listen_addresses=localhost", "-c", "max_connections=200"],
            "env" => [
              %{"name" => "POSTGRES_PASSWORD", "value" => "postgres"},
              %{"name" => "PGDATA", "value" => "/var/lib/postgresql/data/pgdata"}
            ],
            "resources" => %{"requests" => @postgres_requests},
            "securityContext" => restricted(),
            # It names the role, as Docker's check does: run as a UID with no user, pg_isready can't pick one.
            "readinessProbe" => %{
              "exec" => %{"command" => ["pg_isready", "-q", "-h", "127.0.0.1", "-U", "postgres"]},
              "periodSeconds" => 1,
              "failureThreshold" => 1
            },
            "volumeMounts" => [
              disk.("postgres", "/var/lib/postgresql/data"),
              %{"name" => "shm", "mountPath" => "/dev/shm"}
            ]
          }
        ],
        "volumes" => [
          %{"name" => "disk", "persistentVolumeClaim" => %{"claimName" => sandbox.volume}},
          %{"name" => "scratch", "persistentVolumeClaim" => %{"claimName" => Sandbox.scratch_volume(sandbox)}},
          %{"name" => "rail", "emptyDir" => %{}},
          %{"name" => "shm", "emptyDir" => %{"medium" => "Memory", "sizeLimit" => "#{Rail.sandbox_shm_size_gb()}Gi"}}
        ]
      }
    }
  end

  defp restricted do
    %{"allowPrivilegeEscalation" => false, "capabilities" => %{"drop" => ["ALL"]}}
  end

  defp labels(sandbox_id) do
    {key, value} = @managed_by
    %{@label => sandbox_id, key => value}
  end

  # Ready is every container's word: the runner running, and its Postgres answering.
  defp await(%SandboxHostK8s{} = k8s, name, deadline) do
    with {:ok, pod} <- Kube.get_pod(k8s.namespace, name) do
      case state(pod) do
        :ready ->
          :ok

        {:failed, why} ->
          {:error, "The sandbox's pod #{name} failed: #{why}"}

        {:pending, why} ->
          if System.monotonic_time(:millisecond) < deadline do
            Process.sleep(@poll_ms)
            await(k8s, name, deadline)
          else
            {:error, "The sandbox's pod #{name} was not ready in time: #{why}"}
          end
      end
    end
  end

  defp state(%{"status" => %{} = status}) do
    statuses = (status["initContainerStatuses"] || []) ++ (status["containerStatuses"] || [])
    stuck = Enum.find(statuses, &(&1["state"]["waiting"]["reason"] in @stuck))
    init_failed = Enum.find(status["initContainerStatuses"] || [], &((&1["state"]["terminated"]["exitCode"] || 0) != 0))

    cond do
      status["phase"] in ["Failed", "Succeeded"] ->
        {:failed, status["message"] || status["reason"] || status["phase"]}

      stuck ->
        {:failed, "#{stuck["name"]}: #{stuck["state"]["waiting"]["reason"]} #{stuck["state"]["waiting"]["message"]}"}

      init_failed ->
        {:failed, "#{init_failed["name"]} exited with #{init_failed["state"]["terminated"]["exitCode"]}"}

      condition(status, "Ready") == "True" ->
        :ready

      true ->
        {:pending, pending(status)}
    end
  end

  defp state(_pod), do: {:pending, "it has no status yet"}

  defp pending(status) do
    case Enum.find(status["conditions"] || [], &(&1["status"] == "False" and &1["message"])) do
      %{"message" => message} -> message
      nil -> "it is #{status["phase"] || "Pending"}"
    end
  end

  defp condition(status, type) do
    Enum.find_value(status["conditions"] || [], fn
      %{"type" => ^type, "status" => value} -> value
      _other -> nil
    end)
  end

  defp delete_pod(%SandboxHostK8s{} = k8s, name) do
    case Kube.delete_pod(k8s.namespace, name, @stop_grace_seconds) do
      {:ok, _deleting} -> :ok
      {:error, {:kube_api_error, 404, _body}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # What the cluster said when it was last asked, while that is recent enough to stand.
  defp checked(%SandboxHost{reported: %{"checked_at" => at} = reported} = host, now) do
    with {:ok, checked_at, _offset} <- DateTime.from_iso8601(at),
         true <- DateTime.diff(now, checked_at, :second) < @fresh_seconds do
      if reported["error"], do: {:error, reported["error"]}, else: {:ok, host}
    else
      _stale -> :stale
    end
  end

  defp checked(%SandboxHost{}, _now), do: :stale

  # A host that answers again after a while counts as connected anew.
  defp record(%SandboxHost{} = host, reported, now) do
    back? = is_nil(host.seen_at) or DateTime.diff(now, host.seen_at, :second) >= 2 * @fresh_seconds
    reported = Map.put(reported, "checked_at", DateTime.to_iso8601(now))
    connected_at = if back?, do: now, else: host.connected_at

    {1, _rows} =
      Repo.update_all(from(h in SandboxHost, where: h.id == ^host.id),
        set: [reported: reported, seen_at: now, connected_at: connected_at]
      )

    if back?, do: Phoenix.PubSub.broadcast(Rail.PubSub, "sandbox_hosts", {:sandbox_host_changed, host.id})
    %{host | reported: reported, seen_at: now, connected_at: connected_at}
  end

  defp record_error(%SandboxHost{} = host, why, now) do
    reported = Map.merge(host.reported, %{"checked_at" => DateTime.to_iso8601(now), "error" => why})
    {1, _rows} = Repo.update_all(from(h in SandboxHost, where: h.id == ^host.id), set: [reported: reported])
    why
  end

  defp schedulable?(%{"spec" => spec, "status" => status}) do
    spec["unschedulable"] != true and condition(status, "Ready") == "True"
  end

  defp schedulable?(_node), do: false

  defp div_gib(bytes), do: floor(bytes / 1024 ** 3)
end
