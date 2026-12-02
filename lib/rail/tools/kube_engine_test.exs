defmodule Rail.Tools.KubeEngineTest do
  use Rail.DataCase, async: true

  import ExUnit.CaptureLog

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools.Clients.Kube
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxContainer

  @moduletag :real_spawn

  setup {Req.Test, :verify_on_exit!}

  setup do
    stub(Rail, :goth_enabled?, fn -> true end)
    stub(Goth, :fetch, fn Rail.Goth -> {:ok, %Goth.Token{token: "ya29.rail"}} end)

    stub(Rail, :k8s, fn ->
      %{
        namespace: "rail-sandboxes",
        storage_class: nil,
        disk_gb: 20,
        node_selector: %{"cloud.google.com/gke-nodepool" => "sandboxes"},
        tolerations: [%{"key" => "railai.dev/sandboxes", "operator" => "Exists", "effect" => "NoSchedule"}],
        browser_image: "chromedp/headless-shell:140",
        browser_command: "/headless-shell/headless-shell",
        seed_checkout: "/workspace",
        shm_size_gb: 2
      }
    end)

    %{
      sandbox: %Sandbox{id: "sbx_01KTEST", image: "registry.test/app:1", volume: "rail-sbx-01ktest"},
      task: %Task{checkout_path: "/work/app", scratch_path: "/scratch/app"}
    }
  end

  test "a task's pod runs its runner on the task's one claim, made for it, asking for the role's CPUs and memory", %{
    sandbox: sandbox,
    task: task
  } do
    labels = %{"railai.dev/sandbox" => "sbx_01KTEST", "app.kubernetes.io/managed-by" => "rail"}

    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert {"POST", "/api/v1/namespaces/rail-sandboxes/persistentvolumeclaims"} = {conn.method, conn.request_path}

      assert %{
               "kind" => "PersistentVolumeClaim",
               "metadata" => %{"name" => "rail-sbx-01ktest", "labels" => ^labels},
               "spec" =>
                 %{"accessModes" => ["ReadWriteOnce"], "resources" => %{"requests" => %{"storage" => "20Gi"}}} =
                   spec
             } = Jason.decode!(body)

      refute Map.has_key?(spec, "storageClassName")
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})
    end)

    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert {"POST", "/api/v1/namespaces/rail-sandboxes/pods"} = {conn.method, conn.request_path}
      send(self(), {:pod, Jason.decode!(body)})
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-sbx-01ktest-x1"}})
    end)

    assert {:ok, "rail-sbx-01ktest-x1"} = KubeEngine.start(sandbox, task, "tok", %{cpus: 2, memory_gb: 6}, [])
    assert_received {:pod, %{"metadata" => %{"generateName" => "rail-sbx-01ktest-", "labels" => ^labels}, "spec" => spec}}

    assert %{
             "restartPolicy" => "Never",
             "automountServiceAccountToken" => false,
             "enableServiceLinks" => false,
             "nodeSelector" => %{"cloud.google.com/gke-nodepool" => "sandboxes"},
             "tolerations" => [%{"key" => "railai.dev/sandboxes", "operator" => "Exists", "effect" => "NoSchedule"}],
             "securityContext" => %{
               "runAsNonRoot" => true,
               "runAsUser" => 1000,
               "runAsGroup" => 1000,
               "fsGroup" => 1000,
               "seccompProfile" => %{"type" => "RuntimeDefault"}
             },
             "containers" => [
               %{
                 "name" => "runner",
                 "image" => "registry.test/app:1",
                 "command" => ["rail-runner"],
                 "env" => [
                   %{"name" => "RAIL_SANDBOX_URL", "value" => "ws://localhost:4001/sandbox/socket"},
                   %{"name" => "RAIL_SANDBOX_TOKEN", "value" => "tok"},
                   %{"name" => "RAIL_RUNNER_STATE", "value" => "/var/lib/rail-runner"},
                   %{"name" => "RAIL_SEED_CHECKOUT", "value" => "/workspace"}
                 ],
                 "resources" => %{"requests" => %{"cpu" => "2000m", "memory" => "6Gi"}} = resources,
                 "securityContext" => %{"allowPrivilegeEscalation" => false, "capabilities" => %{"drop" => ["ALL"]}},
                 "volumeMounts" => [
                   %{"name" => "disk", "subPath" => "checkout", "mountPath" => "/work/app"},
                   %{"name" => "disk", "subPath" => "scratch", "mountPath" => "/scratch/app"},
                   %{"name" => "disk", "subPath" => "claude", "mountPath" => "/tmp/rail-claude"},
                   %{"name" => "state", "mountPath" => "/var/lib/rail-runner"},
                   %{"name" => "shm", "mountPath" => "/dev/shm"}
                 ]
               }
             ],
             "volumes" => [
               %{"name" => "disk", "persistentVolumeClaim" => %{"claimName" => "rail-sbx-01ktest"}},
               %{"name" => "browser", "emptyDir" => %{}},
               %{"name" => "state", "emptyDir" => %{}},
               %{"name" => "shm", "emptyDir" => %{"medium" => "Memory", "sizeLimit" => "2Gi"}}
             ]
           } = spec

    refute Map.has_key?(resources, "limits")
  end

  test "a task's pod makes its folders on the disk first, then runs its Chrome beside the runner, up before it starts",
       %{sandbox: sandbox, task: task} do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{})))

    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(self(), {:pod, Jason.decode!(body)})
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-sbx-01ktest-x1"}})
    end)

    assert {:ok, _pod} = KubeEngine.start(sandbox, task, "tok", %{cpus: 0.5, memory_gb: 4}, [])
    assert_received {:pod, %{"spec" => %{"initContainers" => [prepare, browser]}}}

    restricted = %{"allowPrivilegeEscalation" => false, "capabilities" => %{"drop" => ["ALL"]}}

    assert %{
             "name" => "prepare",
             "image" => "registry.test/app:1",
             "command" => ["mkdir", "-p", "/disk/checkout", "/disk/scratch", "/disk/claude"],
             "securityContext" => ^restricted,
             "volumeMounts" => [%{"name" => "disk", "mountPath" => "/disk"}]
           } = prepare

    assert %{
             "name" => "browser",
             "image" => "chromedp/headless-shell:140",
             "command" => ["/headless-shell/headless-shell"],
             "restartPolicy" => "Always",
             "securityContext" => ^restricted,
             "resources" => %{"requests" => %{"cpu" => "250m", "memory" => "512Mi"}},
             "env" => [%{"name" => "HOME", "value" => "/tmp"}],
             "startupProbe" => %{"exec" => %{"command" => ["bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/9222"]}},
             "volumeMounts" => [
               %{"name" => "disk", "subPath" => "scratch", "mountPath" => "/scratch/app", "readOnly" => true},
               %{"name" => "browser", "mountPath" => "/tmp"},
               %{"name" => "shm", "mountPath" => "/dev/shm"}
             ]
           } = browser

    assert "--remote-debugging-port=9222" in browser["args"]
    assert KubeEngine.devtools_port() == 9222
  end

  test "the containers a project declares run beside the runner as native sidecars, each up before it starts", %{
    sandbox: sandbox,
    task: task
  } do
    postgres = %SandboxContainer{
      name: "postgres",
      image: "pgvector/pgvector:pg17-trixie",
      args: ["-c", "listen_addresses=localhost"],
      env: %{"POSTGRES_PASSWORD" => "postgres"},
      data: "/var/lib/postgresql/data",
      cpu: 0.25,
      memory: "512Mi",
      ready: {:tcp, 5432}
    }

    redis = %SandboxContainer{
      name: "redis",
      image: "redis:7",
      command: ["redis-server"],
      ready: {:exec, ["redis-cli", "ping"]}
    }

    mail = %SandboxContainer{name: "mail", image: "mailpit:1"}

    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{})))

    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(self(), {:pod, Jason.decode!(body)})
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-sbx-01ktest-x1"}})
    end)

    assert {:ok, _pod} = KubeEngine.start(sandbox, task, "tok", %{cpus: 1, memory_gb: 4}, [postgres, redis, mail])

    assert_received {:pod,
                     %{
                       "spec" => %{
                         "initContainers" => [%{"name" => "prepare"} = prepare, %{"name" => "browser"} | sidecars]
                       }
                     }}

    assert prepare["command"] == ["mkdir", "-p", "/disk/checkout", "/disk/scratch", "/disk/claude", "/disk/data/postgres"]

    assert [
             %{
               "name" => "postgres",
               "image" => "pgvector/pgvector:pg17-trixie",
               "restartPolicy" => "Always",
               "args" => ["-c", "listen_addresses=localhost"],
               "env" => [%{"name" => "POSTGRES_PASSWORD", "value" => "postgres"}],
               "securityContext" => %{"allowPrivilegeEscalation" => false, "capabilities" => %{"drop" => ["ALL"]}},
               "resources" => %{"requests" => %{"cpu" => "250m", "memory" => "512Mi"}},
               "startupProbe" => %{"tcpSocket" => %{"port" => 5432}},
               "volumeMounts" => [
                 %{"name" => "shm", "mountPath" => "/dev/shm"},
                 %{"name" => "disk", "subPath" => "data/postgres", "mountPath" => "/var/lib/postgresql/data"}
               ]
             } = pg,
             %{
               "name" => "redis",
               "command" => ["redis-server"],
               "env" => [],
               "resources" => %{"requests" => %{"cpu" => "100m", "memory" => "256Mi"}},
               "startupProbe" => %{"exec" => %{"command" => ["redis-cli", "ping"]}},
               "volumeMounts" => [%{"name" => "shm", "mountPath" => "/dev/shm"}]
             } = redis_spec,
             %{"name" => "mail"} = mail_spec
           ] = sidecars

    refute Map.has_key?(pg, "command")
    refute Map.has_key?(redis_spec, "args")
    refute Map.has_key?(mail_spec, "startupProbe")
  end

  test "a claim already there is the task's own, kept from its last pod", %{sandbox: sandbox, task: task} do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(409) |> Req.Test.json(%{"message" => "already exists"})))

    Req.Test.expect(Kube, fn conn ->
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-sbx-01ktest-x2"}})
    end)

    assert {:ok, "rail-sbx-01ktest-x2"} = KubeEngine.start(sandbox, task, "tok", %{cpus: 1, memory_gb: 4}, [])
  end

  test "a claim is made in the storage class set for it", %{sandbox: sandbox, task: task} do
    stub(Rail, :k8s, fn ->
      %{
        namespace: "rail-sandboxes",
        storage_class: "hyperdisk-balanced",
        disk_gb: 50,
        node_selector: %{},
        tolerations: [],
        browser_image: "chromedp/headless-shell:140",
        browser_command: "/headless-shell/headless-shell",
        seed_checkout: "/workspace",
        shm_size_gb: 1
      }
    end)

    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      assert %{
               "spec" => %{
                 "storageClassName" => "hyperdisk-balanced",
                 "resources" => %{"requests" => %{"storage" => "50Gi"}}
               }
             } =
               Jason.decode!(body)

      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})
    end)

    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "p"}})))

    assert {:ok, "p"} = KubeEngine.start(sandbox, task, "tok", %{cpus: 1, memory_gb: 4}, [])
  end

  test "a claim the cluster refuses makes no pod", %{sandbox: sandbox, task: task} do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "forbidden"})))

    assert {:error, {:kube_api_error, 403, %{"message" => "forbidden"}}} =
             KubeEngine.start(sandbox, task, "tok", %{cpus: 1, memory_gb: 4}, [])
  end

  test "a pod the cluster refuses is said as the cluster said it", %{sandbox: sandbox, task: task} do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{})))
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(422) |> Req.Test.json(%{"message" => "invalid"})))

    assert {:error, {:kube_api_error, 422, %{"message" => "invalid"}}} =
             KubeEngine.start(sandbox, task, "tok", %{cpus: 1, memory_gb: 4}, [])
  end

  test "a pass's pod has no claim: it works on its image's checkout, and its folders are memory of its own" do
    sandbox = %Sandbox{id: "sbx_01KPASS", kind: :pass, image: "registry.test/app:1"}

    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert {"POST", "/api/v1/namespaces/rail-sandboxes/pods"} = {conn.method, conn.request_path}
      send(self(), {:pod, Jason.decode!(body)})
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-sbx-01kpass-x1"}})
    end)

    assert {:ok, "rail-sbx-01kpass-x1"} =
             KubeEngine.start_pass(sandbox, "tok", ["/home/rail/.claude", "/tmp/rail"], %{cpus: 1, memory_gb: 4})

    assert_received {:pod,
                     %{
                       "metadata" => %{"generateName" => "rail-sbx-01kpass-"},
                       "spec" => %{
                         "initContainers" => [],
                         "containers" => [
                           %{
                             "name" => "runner",
                             "resources" => %{"requests" => %{"cpu" => "1000m", "memory" => "4Gi"}},
                             "volumeMounts" => [
                               %{"name" => "folder-0", "mountPath" => "/home/rail/.claude"},
                               %{"name" => "folder-1", "mountPath" => "/tmp/rail"},
                               %{"name" => "state"},
                               %{"name" => "shm"}
                             ]
                           }
                         ],
                         "volumes" => [
                           %{"name" => "folder-0", "emptyDir" => %{"medium" => "Memory"}},
                           %{"name" => "folder-1", "emptyDir" => %{"medium" => "Memory"}},
                           %{"name" => "state"},
                           %{"name" => "shm"}
                         ]
                       }
                     }}
  end

  test "a pass's pod the cluster refuses starts nothing" do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "forbidden"})))

    assert {:error, {:kube_api_error, 403, _body}} =
             KubeEngine.start_pass(%Sandbox{id: "sbx_01KPASS", image: "app:1"}, "tok", [], %{cpus: 1, memory_gb: 4})
  end

  test "stopping a sandbox deletes its pod, giving its runner time to stop its commands", %{sandbox: sandbox} do
    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert {"DELETE", "/api/v1/namespaces/rail-sandboxes/pods/rail-sbx-01ktest-x1"} = {conn.method, conn.request_path}
      assert %{"gracePeriodSeconds" => 10} = Jason.decode!(body)
      Req.Test.json(conn, %{})
    end)

    assert :ok = KubeEngine.stop(%{sandbox | container_id: "rail-sbx-01ktest-x1"})
  end

  test "stopping a sandbox with no pod asks the cluster nothing", %{sandbox: sandbox} do
    assert :ok = KubeEngine.stop(sandbox)
  end

  test "a pod already gone is deleted all the same" do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "not found"})))
    assert :ok = KubeEngine.delete("rail-sbx-gone")
  end

  test "a pod the cluster will not delete says why" do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "forbidden"})))
    assert {:error, {:kube_api_error, 403, _body}} = KubeEngine.delete("rail-sbx-01ktest-x1")
  end

  test "ending a sandbox's disk deletes its pod and then its claim", %{sandbox: sandbox} do
    Req.Test.expect(Kube, fn conn ->
      assert {"DELETE", "/api/v1/namespaces/rail-sandboxes/pods/rail-sbx-01ktest-x1"} = {conn.method, conn.request_path}
      Req.Test.json(conn, %{})
    end)

    Req.Test.expect(Kube, fn conn ->
      assert {"DELETE", "/api/v1/namespaces/rail-sandboxes/persistentvolumeclaims/rail-sbx-01ktest"} =
               {conn.method, conn.request_path}

      Req.Test.json(conn, %{})
    end)

    assert :ok = KubeEngine.end_disk(%{sandbox | container_id: "rail-sbx-01ktest-x1"})
  end

  test "a claim already gone is ended all the same", %{sandbox: sandbox} do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "not found"})))
    assert :ok = KubeEngine.end_disk(sandbox)
  end

  test "a claim the cluster will not delete is logged, and the disk counts as ended", %{sandbox: sandbox} do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(500) |> Req.Test.json(%{"message" => "etcd"})))

    assert capture_log(fn -> assert :ok = KubeEngine.end_disk(sandbox) end) =~
             "Could not delete claim rail-sbx-01ktest"
  end

  test "a pass's sandbox has no claim to end" do
    assert :ok = KubeEngine.end_disk(%Sandbox{id: "sbx_01KPASS", kind: :pass, image: "app:1"})
  end

  test "what is running is the namespace's pods that carry the sandbox label" do
    pod = %{"metadata" => %{"name" => "rail-sbx-01ktest-x1"}}

    Req.Test.expect(Kube, fn conn ->
      assert {"GET", "/api/v1/namespaces/rail-sandboxes/pods", "labelSelector=railai.dev%2Fsandbox"} =
               {conn.method, conn.request_path, conn.query_string}

      Req.Test.json(conn, %{"items" => [pod]})
    end)

    assert {:ok, [^pod]} = KubeEngine.pods()
    assert KubeEngine.label() == "railai.dev/sandbox"
  end

  test "one pod is read by its name in the namespace" do
    Req.Test.expect(Kube, fn conn ->
      assert {"GET", "/api/v1/namespaces/rail-sandboxes/pods/p-1"} = {conn.method, conn.request_path}
      Req.Test.json(conn, %{"metadata" => %{"name" => "p-1"}})
    end)

    assert {:ok, %{"metadata" => %{"name" => "p-1"}}} = KubeEngine.pod("p-1")
  end

  test "a cluster that can't list its pods says why" do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(503) |> Req.Test.json(%{"message" => "down"})))
    assert {:error, {:kube_api_error, 503, _body}} = KubeEngine.pods()
  end

  test "a pod is running once its runner runs" do
    status = %{"phase" => "Running", "containerStatuses" => [%{"name" => "runner", "state" => %{"running" => %{}}}]}
    assert KubeEngine.pod_state(%{"status" => status}) == :running
  end

  test "a pod that stopped has failed, saying why" do
    assert KubeEngine.pod_state(%{"status" => %{"phase" => "Failed", "message" => "The node was low on memory."}}) ==
             {:failed, "The node was low on memory."}

    assert KubeEngine.pod_state(%{"status" => %{"phase" => "Failed", "reason" => "Evicted"}}) == {:failed, "Evicted"}
    assert KubeEngine.pod_state(%{"status" => %{"phase" => "Succeeded"}}) == {:failed, "it stopped (Succeeded)"}

    runner = fn terminated -> %{"name" => "runner", "state" => %{"terminated" => terminated}} end

    assert KubeEngine.pod_state(%{
             "status" => %{
               "phase" => "Failed",
               "containerStatuses" => [runner.(%{"exitCode" => 1, "message" => "boom\n"})]
             }
           }) == {:failed, "runner: boom"}

    assert KubeEngine.pod_state(%{
             "status" => %{"phase" => "Failed", "containerStatuses" => [runner.(%{"exitCode" => 2})]}
           }) ==
             {:failed, "runner: exited with 2"}
  end

  test "a pod stuck on an image or a container that will not start has failed, naming the container" do
    for reason <- ["ImagePullBackOff", "ErrImagePull", "CrashLoopBackOff", "CreateContainerConfigError"] do
      status = %{
        "phase" => "Pending",
        "initContainerStatuses" => [
          %{"name" => "postgres", "state" => %{"waiting" => %{"reason" => reason, "message" => "no such image"}}}
        ]
      }

      assert KubeEngine.pod_state(%{"status" => status}) == {:failed, "postgres: #{reason} no such image"}
    end
  end

  test "a pod whose init container exited with an error has failed" do
    status = %{
      "phase" => "Pending",
      "initContainerStatuses" => [
        %{"name" => "prepare", "state" => %{"terminated" => %{"exitCode" => 0}}},
        %{"name" => "browser", "state" => %{"terminated" => %{"exitCode" => 1}}}
      ]
    }

    assert KubeEngine.pod_state(%{"status" => status}) == {:failed, "browser exited with 1"}
  end

  test "a pod the cluster has yet to place waits, saying what holds it" do
    unscheduled = %{
      "phase" => "Pending",
      "conditions" => [
        %{"type" => "Initialized", "status" => "True"},
        %{"type" => "PodScheduled", "status" => "False", "message" => "0/4 nodes are available: Insufficient memory."}
      ]
    }

    assert KubeEngine.pod_state(%{"status" => unscheduled}) ==
             {:waiting, "0/4 nodes are available: Insufficient memory."}

    pulling = %{
      "phase" => "Pending",
      "initContainerStatuses" => [%{"name" => "prepare", "state" => %{"running" => %{}}}],
      "containerStatuses" => [%{"name" => "runner", "state" => %{"waiting" => %{"reason" => "PodInitializing"}}}]
    }

    assert KubeEngine.pod_state(%{"status" => pulling}) == {:waiting, "it is Pending"}
    assert KubeEngine.pod_state(%{"status" => %{}}) == {:waiting, "it is Pending"}
    assert KubeEngine.pod_state(%{"metadata" => %{"name" => "p"}}) == {:waiting, "the cluster has yet to take it"}
  end

  test "why a cluster did not answer reads for a person" do
    assert KubeEngine.describe({:kube_api_error, 403, %{"message" => "forbidden"}}) == "403: forbidden"
    assert KubeEngine.describe({:kube_api_error, 401, ""}) == "The cluster answered 401"
    assert KubeEngine.describe(:not_in_cluster) == "Rail isn't running in a cluster"
    assert KubeEngine.describe(:goth_disabled) == "Goth is off, so Rail has no Google identity to reach the cluster as"
    assert KubeEngine.describe({:goth_unavailable, :timeout}) == "No Google token from Goth: :timeout"
    assert KubeEngine.describe(%Req.TransportError{reason: :econnrefused}) == "connection refused"
    assert KubeEngine.describe("Already said") == "Already said"
    assert KubeEngine.describe(:enoent) == ":enoent"
  end

  test "a sandbox's claim is named for it in the lowercase the API takes" do
    assert KubeEngine.volume_name("sbx_01KTEST") == "rail-sbx-01ktest"
  end
end
