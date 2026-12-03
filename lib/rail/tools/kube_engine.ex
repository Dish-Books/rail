defmodule Rail.Tools.KubeEngine do
  @moduledoc """
  Where every sandbox runs: a pod in Rail's cluster, driven through the cluster's API as Rail's own service account
  (`Rail.Tools.Clients.Kube`). Kubernetes schedules it, and nothing of Rail's own holds a pod back.

  - **A task's disk** is one PersistentVolumeClaim in `Rail.k8s/0`'s namespace, kept between pods. The checkout, the
    scratch folder, Claude Code's config with the task's conversations, and each declared container's data are folders
    on it, mounted by `subPath`.
  - **A task's pod** runs `rail-runner` in the project's image (`Project.sandbox_image`), pulled again for every pod
    since its tag moves with the default branch. The pod as a whole asks for the CPUs and memory of the command that
    started it and sets no limits, so it uses whatever its node leaves idle. No container asks for its own, so the
    containers in a pod share what it has evenly when they all want more. While it runs, the pod is resized in place
    to what the commands running in it ask for together, so a command that joins a pod another started still gets
    its own CPUs and memory.
    Beside it, as native sidecars that are up before it starts: the task's Chrome, and the containers the project's
    `.rail/sandbox.yml` declares (`Rail.Tools.Schemas.SandboxContainer`).
  - **A pass's pod** has no claim: it works on the checkout of the default branch its image carries, and the folders
    it writes are memory of its own.
  - **Stopping** deletes the pod and keeps the claim; **ending** deletes the claim too.
  - **What is running** is the namespace's pods carrying the sandbox label.

  Rail never execs into a pod: everything after the runner's hello goes over its socket.
  """

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools.Clients.Kube
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxContainer

  require Logger

  @label "railai.dev/sandbox"
  @managed_by {"app.kubernetes.io/managed-by", "rail"}
  @uid 1000
  @stop_grace_seconds 10
  @devtools_port 9222
  @state_dir "/var/lib/rail-runner"
  @stuck [
    "ImagePullBackOff",
    "ErrImagePull",
    "ErrImageNeverPull",
    "InvalidImageName",
    "CreateContainerConfigError",
    "CreateContainerError",
    "CrashLoopBackOff"
  ]

  @doc "Where a task's Chrome listens, on its pod's loopback."
  def devtools_port, do: @devtools_port

  @doc "The label every sandbox's pod and claim carry, valued with the sandbox's id."
  def label, do: @label

  @doc "The name a sandbox's claim and pods are made from: the API takes only lowercase names."
  def volume_name(sandbox_id), do: "rail-" <> (sandbox_id |> String.downcase() |> String.replace("_", "-"))

  @doc """
  Makes `sandbox`'s claim if it has none and creates a pod on it whose runner dials Rail with `token`, asking the
  cluster for `requests` (`%{cpus: cpus, memory_gb: gb}`), with `containers` beside it. Returns `{:ok, pod_name}` once
  the cluster has taken the pod, or `{:error, reason}`: it does not wait for the pod to be scheduled, which the
  cluster may take a while over.
  """
  def start(%Sandbox{} = sandbox, %Task{} = task, token, requests, containers) do
    k8s = Rail.k8s()

    with :ok <- claim(k8s, sandbox) do
      k8s.namespace |> Kube.create_pod(task_pod(sandbox, task, token, requests, containers, k8s)) |> named()
    end
  end

  @doc """
  Creates `sandbox`'s pod for a pass: its runner works on the image's checkout, and `folders` are memory of its own.
  Returns `{:ok, pod_name}` or `{:error, reason}`.
  """
  def start_pass(%Sandbox{} = sandbox, token, folders, requests) do
    k8s = Rail.k8s()
    k8s.namespace |> Kube.create_pod(pass_pod(sandbox, token, folders, requests, k8s)) |> named()
  end

  @doc """
  Resizes `sandbox`'s running pod in place to `requests` (`%{cpus: cpus, memory_gb: gb}`), without restarting it.
  Returns `:ok`, or `{:error, reason}` when the cluster refuses.
  """
  def resize(%Sandbox{container_id: name}, requests) when is_binary(name) do
    body = %{"spec" => %{"resources" => %{"requests" => requests_body(requests)}}}

    with {:ok, _resized} <- Kube.resize_pod(Rail.k8s().namespace, name, body), do: :ok
  end

  @doc "Deletes `sandbox`'s pod, giving its runner time to stop its commands, and keeps its claim."
  def stop(%Sandbox{container_id: name}) when is_binary(name), do: delete(name)
  def stop(%Sandbox{}), do: :ok

  @doc "Deletes `sandbox`'s pod, if it has one, and its claim, whose disk goes once the pod is gone."
  def end_disk(%Sandbox{} = sandbox) do
    _stopped = stop(sandbox)

    if is_binary(sandbox.volume) do
      case Kube.delete_pvc(Rail.k8s().namespace, sandbox.volume) do
        {:ok, _deleting} -> :ok
        {:error, {:kube_api_error, 404, _body}} -> :ok
        {:error, reason} -> Logger.warning("Could not delete claim #{sandbox.volume}: #{inspect(reason)}")
      end
    end

    :ok
  end

  @doc "The sandbox pods in the namespace: `{:ok, pods}`, or `{:error, reason}` when the cluster can't say."
  def pod(name) do
    Kube.get_pod(Rail.k8s().namespace, name)
  end

  def pods do
    with {:ok, %{"items" => items}} <- Kube.list_pods(Rail.k8s().namespace, @label), do: {:ok, items}
  end

  @doc "Deletes pod `name`, as reconciling does for one no sandbox owns. A pod already gone is `:ok`."
  def delete(name) do
    case Kube.delete_pod(Rail.k8s().namespace, name, @stop_grace_seconds) do
      {:ok, _deleting} -> :ok
      {:error, {:kube_api_error, 404, _body}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Where a pod stands, for a person: `:running` once its runner runs, `{:waiting, why}` while the cluster finds room or
  pulls its images, or `{:failed, why}` when it never will run.
  """
  def pod_state(%{"status" => %{} = status}) do
    statuses = (status["initContainerStatuses"] || []) ++ (status["containerStatuses"] || [])
    stuck = Enum.find(statuses, &(&1["state"]["waiting"]["reason"] in @stuck))
    failed_init = Enum.find(status["initContainerStatuses"] || [], &failed?/1)

    cond do
      status["phase"] in ["Failed", "Succeeded"] ->
        {:failed, status["message"] || exited(statuses) || status["reason"] || "it stopped (#{status["phase"]})"}

      stuck ->
        {:failed, "#{stuck["name"]}: #{stuck["state"]["waiting"]["reason"]} #{stuck["state"]["waiting"]["message"]}"}

      failed_init ->
        {:failed, "#{failed_init["name"]} exited with #{failed_init["state"]["terminated"]["exitCode"]}"}

      Enum.any?(
        status["containerStatuses"] || [],
        &match?(%{"name" => "runner", "state" => %{"running" => _running}}, &1)
      ) ->
        :running

      true ->
        {:waiting, waiting(status)}
    end
  end

  def pod_state(_pod), do: {:waiting, "the cluster has yet to take it"}

  @doc "Why the cluster did not answer, as a person reads it."
  def describe({:kube_api_error, status, %{"message" => message}}), do: "#{status}: #{message}"
  def describe({:kube_api_error, status, _body}), do: "The cluster answered #{status}"
  def describe(:not_in_cluster), do: "Rail isn't running in a cluster"

  def describe({:no_service_account_token, reason}),
    do: "Rail's pod has no service account token to sign in to the cluster with: #{inspect(reason)}"

  def describe(%{__exception__: true} = exception), do: Exception.message(exception)
  def describe(other) when is_binary(other), do: other
  def describe(other), do: inspect(other)

  defp failed?(%{"state" => %{"terminated" => %{"exitCode" => code}}}), do: code != 0
  defp failed?(_container), do: false

  defp exited(statuses) do
    with %{"name" => name, "state" => %{"terminated" => terminated}} <- Enum.find(statuses, &failed?/1) do
      why = String.trim(terminated["message"] || "")
      "#{name}: " <> if(why == "", do: "exited with #{terminated["exitCode"]}", else: why)
    end
  end

  defp named({:ok, %{"metadata" => %{"name" => name}}}), do: {:ok, name}
  defp named({:error, reason}), do: {:error, reason}

  defp claim(k8s, %Sandbox{volume: name, id: sandbox_id}) do
    spec =
      Map.merge(
        %{"accessModes" => ["ReadWriteOnce"], "resources" => %{"requests" => %{"storage" => "#{k8s.disk_gb}Gi"}}},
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

  defp task_pod(%Sandbox{} = sandbox, %Task{} = task, token, requests, containers, k8s) do
    disk = fn sub_path, path -> %{"name" => "disk", "mountPath" => path, "subPath" => sub_path} end
    data = for %SandboxContainer{data: path, name: name} <- containers, path, do: "data/#{name}"

    prepare = %{
      "name" => "prepare",
      "image" => sandbox.image,
      "imagePullPolicy" => "Always",
      "command" => ["mkdir", "-p" | Enum.map(["checkout", "scratch", "claude" | data], &"/disk/#{&1}")],
      "securityContext" => restricted(),
      "terminationMessagePolicy" => "FallbackToLogsOnError",
      "volumeMounts" => [%{"name" => "disk", "mountPath" => "/disk"}]
    }

    browser = %{
      "name" => "browser",
      "image" => k8s.browser_image,
      "restartPolicy" => "Always",
      "command" => [k8s.browser_command],
      "args" => browser_args(),
      "securityContext" => restricted(),
      "terminationMessagePolicy" => "FallbackToLogsOnError",
      "env" => [%{"name" => "HOME", "value" => "/tmp"}],
      "startupProbe" => %{
        "exec" => %{"command" => ["bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/#{@devtools_port}"]},
        "periodSeconds" => 1,
        "failureThreshold" => 60
      },
      "volumeMounts" => [
        Map.put(disk.("scratch", task.scratch_path), "readOnly", true),
        %{"name" => "browser", "mountPath" => "/tmp"},
        %{"name" => "shm", "mountPath" => "/dev/shm"}
      ]
    }

    mounts = [
      disk.("checkout", task.checkout_path),
      disk.("scratch", task.scratch_path),
      disk.("claude", Backend.sandbox_config_dir())
    ]

    runner = runner(sandbox, token, mounts)

    pod(sandbox, k8s, requests, [prepare, browser | Enum.map(containers, &sidecar(&1, disk))], runner, [
      %{"name" => "disk", "persistentVolumeClaim" => %{"claimName" => sandbox.volume}},
      %{"name" => "browser", "emptyDir" => %{}}
    ])
  end

  defp pass_pod(%Sandbox{} = sandbox, token, folders, requests, k8s) do
    indexed = Enum.with_index(folders)
    mounts = for {path, index} <- indexed, do: %{"name" => "folder-#{index}", "mountPath" => path}
    volumes = for {_path, index} <- indexed, do: %{"name" => "folder-#{index}", "emptyDir" => %{"medium" => "Memory"}}
    pod(sandbox, k8s, requests, [], runner(sandbox, token, mounts), volumes)
  end

  defp pod(%Sandbox{} = sandbox, k8s, requests, init_containers, runner, volumes) do
    %{
      "apiVersion" => "v1",
      "kind" => "Pod",
      "metadata" => %{"generateName" => "#{volume_name(sandbox.id)}-", "labels" => labels(sandbox.id)},
      "spec" => %{
        "restartPolicy" => "Never",
        "automountServiceAccountToken" => false,
        "enableServiceLinks" => false,
        "terminationGracePeriodSeconds" => @stop_grace_seconds,
        "resources" => %{"requests" => requests_body(requests)},
        "nodeSelector" => k8s.node_selector,
        "tolerations" => k8s.tolerations,
        "securityContext" => %{
          "runAsNonRoot" => true,
          "runAsUser" => @uid,
          "runAsGroup" => @uid,
          "fsGroup" => @uid,
          "fsGroupChangePolicy" => "OnRootMismatch",
          "seccompProfile" => %{"type" => "RuntimeDefault"}
        },
        "initContainers" => init_containers,
        "containers" => [runner],
        "volumes" =>
          volumes ++
            [
              %{"name" => "state", "emptyDir" => %{}},
              %{"name" => "shm", "emptyDir" => %{"medium" => "Memory", "sizeLimit" => "#{k8s.shm_size_gb}Gi"}}
            ]
      }
    }
  end

  defp runner(%Sandbox{} = sandbox, token, mounts) do
    %{
      "name" => "runner",
      "image" => sandbox.image,
      "imagePullPolicy" => "Always",
      "command" => ["rail-runner"],
      "env" => [
        %{"name" => "RAIL_SANDBOX_URL", "value" => Rail.sandbox_url()},
        %{"name" => "RAIL_SANDBOX_TOKEN", "value" => token},
        %{"name" => "RAIL_RUNNER_STATE", "value" => @state_dir},
        %{"name" => "RAIL_SEED_CHECKOUT", "value" => Rail.k8s().seed_checkout}
      ],
      "securityContext" => restricted(),
      "terminationMessagePolicy" => "FallbackToLogsOnError",
      "volumeMounts" =>
        mounts ++ [%{"name" => "state", "mountPath" => @state_dir}, %{"name" => "shm", "mountPath" => "/dev/shm"}]
    }
  end

  defp sidecar(%SandboxContainer{} = container, disk) do
    probe =
      case container.ready do
        {:tcp, port} -> %{"tcpSocket" => %{"port" => port}, "periodSeconds" => 1, "failureThreshold" => 120}
        {:exec, command} -> %{"exec" => %{"command" => command}, "periodSeconds" => 1, "failureThreshold" => 120}
        nil -> nil
      end

    mounts = if container.data, do: [disk.("data/#{container.name}", container.data)], else: []

    %{
      "name" => container.name,
      "image" => container.image,
      "restartPolicy" => "Always",
      "env" => Enum.map(container.env, fn {name, value} -> %{"name" => name, "value" => value} end),
      "securityContext" => restricted(),
      "terminationMessagePolicy" => "FallbackToLogsOnError",
      "volumeMounts" => [%{"name" => "shm", "mountPath" => "/dev/shm"} | mounts]
    }
    |> put_if("command", container.command)
    |> put_if("args", container.args)
    |> put_if("startupProbe", probe)
  end

  defp browser_args do
    [
      "--remote-debugging-address=127.0.0.1",
      "--remote-debugging-port=#{@devtools_port}",
      "--remote-allow-origins=*",
      "--user-data-dir=/tmp/profile",
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-background-timer-throttling",
      "--disable-renderer-backgrounding",
      "--disable-backgrounding-occluded-windows",
      "--disable-gpu",
      "--use-gl=angle",
      "--use-angle=swiftshader",
      "--no-sandbox",
      "about:blank"
    ]
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp requests_body(%{cpus: cpus, memory_gb: gb}), do: %{"cpu" => "#{round(cpus * 1000)}m", "memory" => "#{gb}Gi"}

  defp restricted, do: %{"allowPrivilegeEscalation" => false, "capabilities" => %{"drop" => ["ALL"]}}

  defp labels(sandbox_id) do
    {key, value} = @managed_by
    %{@label => sandbox_id, key => value}
  end

  defp waiting(status) do
    case Enum.find(status["conditions"] || [], &(&1["status"] == "False" and &1["message"])) do
      %{"message" => message} -> message
      nil -> "it is #{status["phase"] || "Pending"}"
    end
  end
end
