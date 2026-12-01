defmodule Rail.Tools.KubeEngineTest do
  # A k8s host's sandboxes, on the suite's fake cluster. Rail's own host has 2 CPUs for sandboxes: 4, less the shared
  # browser's 2, so a command that reserves 4 goes to the cluster.
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.Clients.Kube
  alias Rail.Tools.KubeEngine
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxHost
  alias RailTest.FakeKube

  @gib 1024 ** 3

  setup do
    Req.Test.stub(Docker, fn %{method: "GET", request_path: "/info"} = conn ->
      Req.Test.json(conn, %{"NCPU" => 4, "MemTotal" => 16 * @gib, "Architecture" => "aarch64"})
    end)

    stub(Rail, :sandbox_runtime, fn -> :docker end)
    stub(Rail.Git, :sync_checkout, fn _task -> :ok end)

    kube =
      FakeKube.start(%{
        nodes: [
          FakeKube.node("pool-1", "4", "16Gi"),
          FakeKube.node("pool-2", "3920m", "16777216Ki"),
          # None of these counts: one is not Ready, one cordoned, one of another architecture, and one says nothing
          # of itself.
          FakeKube.node("pool-3", "4", "16Gi", ready: false),
          FakeKube.node("pool-6", "4", "16Gi", arch: "amd64"),
          FakeKube.node("pool-4", "4", "16Gi", unschedulable: true),
          %{
            "metadata" => %{
              "name" => "pool-5",
              "labels" => %{"cloud.google.com/gke-nodepool" => "rail-sandboxes", "kubernetes.io/arch" => "arm64"}
            }
          }
        ]
      })

    key = "KUB#{System.unique_integer([:positive])}"
    tmp_dir = Path.join(System.tmp_dir!(), "kube_engine_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Kube",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        clone_path: Path.join(tmp_dir, "clone")
      })

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        stage: :engineer,
        cli: :claude,
        name: "Engineer",
        model: "claude-kube",
        reserved_cpus: 1,
        system_prompt: "Build it."
      })

    issue =
      %Issue{}
      |> Issue.changeset(%{project_id: project.id, identifier: "#{key}-1", title: "Kube", state: :todo})
      |> Repo.insert!()

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          worktree_name: "kube-1",
          worktree_path: Path.join(tmp_dir, "kube-1/repo"),
          scratch_path: Path.join(tmp_dir, "scratch")
        },
        project.id
      )
      |> Repo.insert!()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    %{host: k8s_host(), kube: kube, project: project, run: run, task: task}
  end

  test "a command that does not fit on Rail's own host runs in a pod on the cluster, on disks of its own", %{
    host: %SandboxHost{id: host_id},
    kube: kube,
    run: run,
    task: %{worktree_path: worktree_path, scratch_path: scratch_path}
  } do
    assert {:ok, %OsProcess{status: :running, sandbox_id: sandbox_id, container_id: nil}} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)

    volume = "rail-" <> (sandbox_id |> String.downcase() |> String.replace("_", "-"))
    pod_name = "#{volume}-x1"

    assert %Sandbox{
             engine: :k8s,
             host_id: ^host_id,
             status: :starting,
             image: "registry.test/rail/rail-sandbox:1",
             volume: ^volume,
             container_id: ^pod_name
           } = sandbox = Repo.get!(Sandbox, sandbox_id)

    scratch = "#{volume}-scratch"
    labels = %{"railai.dev/sandbox" => sandbox_id, "app.kubernetes.io/managed-by" => "rail"}

    assert %{
             ^volume => %{
               "metadata" => %{"labels" => ^labels},
               "spec" => %{"accessModes" => ["ReadWriteOnce"], "resources" => %{"requests" => %{"storage" => "50Gi"}}}
             },
             ^scratch => %{"spec" => %{"resources" => %{"requests" => %{"storage" => "10Gi"}}}}
           } = FakeKube.get(kube, :pvcs)

    refute Map.has_key?(FakeKube.get(kube, :pvcs)[volume]["spec"], "storageClassName")

    %{^pod_name => %{"metadata" => %{"labels" => ^labels}, "spec" => spec}} = FakeKube.get(kube, :pods)

    assert %{
             "restartPolicy" => "Never",
             "automountServiceAccountToken" => false,
             "enableServiceLinks" => false,
             "nodeSelector" => %{"cloud.google.com/gke-nodepool" => "rail-sandboxes", "kubernetes.io/arch" => "arm64"},
             "tolerations" => [
               %{"key" => "railai.dev/sandboxes", "operator" => "Equal", "value" => "true", "effect" => "NoSchedule"},
               %{"key" => "kubernetes.io/arch", "operator" => "Equal", "value" => "arm64", "effect" => "NoSchedule"}
             ],
             "securityContext" => %{"runAsNonRoot" => true, "runAsUser" => 1000, "runAsGroup" => 1000, "fsGroup" => 1000},
             "initContainers" => [
               %{
                 "name" => "rail-runner",
                 "image" => "registry.test/rail/rail-runner:1",
                 "command" => ["sh", "-c", "cp /rail-runner /opt/rail/rail-runner" <> _rest]
               }
             ],
             "containers" => [
               %{
                 "name" => "runner",
                 "image" => "registry.test/rail/rail-sandbox:1",
                 "command" => ["/opt/rail/rail-runner"],
                 # Little CPU and no limit, so it takes what its node leaves idle; the memory it will use.
                 "resources" => %{"requests" => %{"cpu" => "250m", "memory" => "4Gi"}} = resources,
                 "env" => [
                   %{"name" => "RAIL_SANDBOX_URL", "value" => "ws://10.128.0.2:4001/sandbox/socket"},
                   %{"name" => "RAIL_SANDBOX_TOKEN", "value" => token},
                   %{"name" => "RAIL_RUNNER_STATE", "value" => "/opt/rail/state"}
                 ],
                 "securityContext" => %{"allowPrivilegeEscalation" => false, "capabilities" => %{"drop" => ["ALL"]}},
                 "volumeMounts" => [
                   %{"name" => "disk", "subPath" => "checkout", "mountPath" => ^worktree_path},
                   %{"name" => "scratch", "mountPath" => ^scratch_path},
                   %{"name" => "rail", "mountPath" => "/opt/rail"},
                   %{"name" => "shm", "mountPath" => "/dev/shm"}
                 ]
               },
               %{
                 "name" => "postgres",
                 "image" => "pgvector/pgvector:pg17-trixie",
                 "readinessProbe" => %{
                   "exec" => %{"command" => ["pg_isready", "-q", "-h", "127.0.0.1", "-U", "postgres"]}
                 },
                 "volumeMounts" => [
                   %{"name" => "disk", "subPath" => "postgres", "mountPath" => "/var/lib/postgresql/data"} | _shm
                 ]
               }
             ],
             "volumes" => [
               %{"name" => "disk", "persistentVolumeClaim" => %{"claimName" => ^volume}},
               %{"name" => "scratch", "persistentVolumeClaim" => %{"claimName" => ^scratch}},
               %{"name" => "rail", "emptyDir" => %{}},
               %{"name" => "shm", "emptyDir" => %{"medium" => "Memory"}}
             ]
           } = spec

    assert sandbox.token_hash == :crypto.hash(:sha256, token)
    refute Map.has_key?(resources, "limits")

    # The task's next command joins the pod it has.
    assert {:ok, %OsProcess{sandbox_id: ^sandbox_id}} =
             Tools.start_command_process(run, :ci, "mix test", reserved_cpus: 1)

    assert [^pod_name] = kube |> FakeKube.get(:pods) |> Map.keys()

    assert [%{host: nil}, %{host: %SandboxHost{id: ^host_id}, reserved_cpus: 5, live: [%Sandbox{id: ^sandbox_id}]}] =
             Tools.list_sandbox_hosts()
  end

  test "a cluster's capacity is what its pool's Ready, schedulable nodes allocate, asked again only once it is stale",
       %{host: %SandboxHost{id: host_id}} do
    assert [_rail, %{host: host, online?: true, cpus: 7, memory_gb: 32, slots: nil, error: nil}] =
             Tools.list_sandbox_hosts()

    assert_received {:kube, "GET", "/version", nil}
    assert_received {:kube, "GET", "/api/v1/nodes", nil}

    assert %SandboxHost{
             id: ^host_id,
             reported: %{"cpus" => 7, "memory_gb" => 32, "nodes" => 2, "version" => "v1.33.4-gke.1"},
             connected_at: %DateTime{} = connected_at,
             seen_at: %DateTime{}
           } = host

    assert %SandboxHost{reported: %{"cpus" => 7}, connected_at: ^connected_at} = Repo.get!(SandboxHost, host_id)

    assert [_rail, %{online?: true, cpus: 7}] = Tools.list_sandbox_hosts()
    refute_received {:kube, "GET", "/version", nil}

    # A host that answers again soon after keeps when it first did.
    assert {:ok, %SandboxHost{connected_at: ^connected_at}} =
             KubeEngine.capacity(Repo.get!(SandboxHost, host_id), DateTime.shift(DateTime.utc_now(), second: 45))
  end

  test "a cluster that does not answer is a host offline, which keeps what it last said and places nothing", %{
    host: %SandboxHost{id: host_id},
    kube: kube,
    run: run
  } do
    FakeKube.update(kube, &%{&1 | down: true})

    assert [_rail, %{online?: false, cpus: nil, error: "503: the cluster is down"}] = Tools.list_sandbox_hosts()
    assert_received {:kube, "GET", "/version", nil}

    assert {:error, "It needs 4 CPUs, and no host it could run on has more than 2 CPUs" <> _rest} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)

    # It is not asked again for 30 seconds: admission never waits on a cluster that is down.
    refute_received {:kube, "GET", "/version", nil}

    # One that answered before keeps what it said, so a command waits for it rather than being refused.
    host = Repo.get!(SandboxHost, host_id)
    Repo.update!(SandboxHost.connection_changeset(host, %{reported: %{"cpus" => 7, "memory_gb" => 32}}))

    assert [_rail, %{online?: false, cpus: 7, error: "503: the cluster is down"}] = Tools.list_sandbox_hosts()

    assert {:ok, %OsProcess{status: :waiting_for_resources}} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)
  end

  test "why a cluster did not answer reads for a person" do
    assert KubeEngine.describe({:kube_api_error, 401, ""}) == "The cluster answered 401"
    assert KubeEngine.describe(:not_in_cluster) == "Rail isn't running in a cluster"
    assert KubeEngine.describe(:goth_disabled) == "Goth is off, so Rail has no Google identity to reach the cluster as"
    assert KubeEngine.describe({:goth_unavailable, :timeout}) == "No Google token from Goth: :timeout"
    assert KubeEngine.describe(%Req.TransportError{reason: :econnrefused}) == "connection refused"
    assert KubeEngine.describe(:enoent) == ":enoent"
  end

  test "a sandbox whose k8s host was removed has its disks deleted, and the task gets a new one where there is room",
       %{host: host, kube: kube, run: run, task: task} do
    gone =
      Repo.insert!(%Sandbox{
        task_id: task.id,
        host_id: host.id,
        engine: :k8s,
        image: "registry.test/rail/rail-sandbox:1",
        volume: "rail-sbx-old",
        status: :stopped
      })

    for claim <- ["rail-sbx-old", "rail-sbx-old-scratch"], do: FakeKube.update(kube, &put_in(&1, [:pvcs, claim], %{}))
    {:ok, _removed} = Tools.remove_sandbox_host(system_scope(), host)
    %SandboxHost{id: replacement_id} = k8s_host()

    assert {:ok, %OsProcess{sandbox_id: sandbox_id}} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)

    assert %Sandbox{status: :ended} = Repo.reload!(gone)
    assert %Sandbox{engine: :k8s, host_id: ^replacement_id, volume: volume} = Repo.get!(Sandbox, sandbox_id)
    refute Map.has_key?(FakeKube.get(kube, :pvcs), "rail-sbx-old")
    assert Map.has_key?(FakeKube.get(kube, :pvcs), volume)
  end

  test "a project's own image is the one its pod runs, on the pool's architecture, with the storage class and memory asked for",
       %{host: host, kube: kube, project: project, run: run} do
    {:ok, _host} =
      Tools.update_sandbox_host(system_scope(), host, %{
        "k8s" => %{"storage_class" => "hyperdisk-balanced", "arch" => "amd64", "taint" => ""}
      })

    Repo.update!(Ecto.Changeset.change(project, sandbox_image: "registry.test/dishbooks/sandbox:abc"))

    # The amd64 pool is one node of 4 CPUs and 16 GB; a command that reserves more memory than the host's 4 GB asks for it.
    assert {:ok, %OsProcess{sandbox_id: sandbox_id}} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4, reserved_memory_gb: 8)

    assert_received {:kube, "GET", "/api/v1/nodes", nil}

    assert %Sandbox{image: "registry.test/dishbooks/sandbox:abc", volume: volume} = Repo.get!(Sandbox, sandbox_id)
    assert %{^volume => %{"spec" => %{"storageClassName" => "hyperdisk-balanced"}}} = FakeKube.get(kube, :pvcs)
    [pod] = kube |> FakeKube.get(:pods) |> Map.values()

    assert %{
             "nodeSelector" => %{"kubernetes.io/arch" => "amd64"},
             "tolerations" => [],
             "containers" => [%{"resources" => %{"requests" => %{"memory" => "8Gi"}}} | _postgres]
           } = pod["spec"]

    assert %{"containers" => [%{"image" => "registry.test/dishbooks/sandbox:abc"} | _postgres]} = pod["spec"]
  end

  test "a pod that never gets ready starts nothing, says why, and leaves no pod behind, keeping its disks", %{
    kube: kube,
    run: run
  } do
    stuck = %{
      "phase" => "Pending",
      "containerStatuses" => [
        %{"name" => "runner", "state" => %{"waiting" => %{"reason" => "ImagePullBackOff", "message" => "no such image"}}}
      ]
    }

    failed_init = %{
      "phase" => "Pending",
      "initContainerStatuses" => [%{"name" => "rail-runner", "state" => %{"terminated" => %{"exitCode" => 1}}}]
    }

    evicted = %{"phase" => "Failed", "reason" => "Evicted"}

    for {status, why} <- [
          {stuck, "runner: ImagePullBackOff no such image"},
          {failed_init, "rail-runner exited with 1"},
          {evicted, "Evicted"}
        ] do
      FakeKube.update(kube, &%{&1 | pod_status: fn _pod -> status end})

      assert {:error, "The sandbox's pod rail-sbx-" <> rest} =
               Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)

      assert String.ends_with?(rest, " failed: #{why}")
      assert FakeKube.get(kube, :pods) == %{}
      assert map_size(FakeKube.get(kube, :pvcs)) == 2
    end
  end

  test "a pod still unscheduled when its time is up starts nothing, saying what held it", %{kube: kube, run: run} do
    stub(Rail, :k8s_ready_ms, fn -> 0 end)

    unscheduled = %{
      "phase" => "Pending",
      "conditions" => [
        %{"type" => "PodScheduled", "status" => "False", "message" => "0/4 nodes are available: Insufficient memory."}
      ]
    }

    for {status, why} <- [
          {unscheduled, "0/4 nodes are available: Insufficient memory."},
          {%{"phase" => "Pending"}, "it is Pending"},
          {nil, "it has no status yet"}
        ] do
      FakeKube.update(kube, &%{&1 | pod_status: fn _pod -> status end})

      assert {:error, "The sandbox's pod rail-sbx-" <> rest} =
               Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)

      assert String.ends_with?(rest, " was not ready in time: #{why}")
      assert FakeKube.get(kube, :pods) == %{}
    end
  end

  test "a pod still coming up is waited on until it is ready", %{run: run} do
    {:ok, asked} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(Kube, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/api/v1/namespaces/rail-sandboxes/pods/" <> name} ->
          ready? = Agent.get_and_update(asked, &{&1 > 0, &1 + 1})
          Req.Test.json(conn, %{"metadata" => %{"name" => name}, "status" => if(ready?, do: FakeKube.ready(), else: %{})})

        {"POST", "/api/v1/namespaces/rail-sandboxes/pods"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-sbx-pod"}})

        {"POST", _claims} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})

        {"GET", "/version"} ->
          Req.Test.json(conn, %{"gitVersion" => "v1.33.4"})

        {"GET", "/api/v1/nodes"} ->
          Req.Test.json(conn, %{"items" => [FakeKube.node("pool-1", "8", "32Gi")]})
      end
    end)

    assert {:ok, %OsProcess{sandbox_id: sandbox_id}} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)

    assert %Sandbox{container_id: "rail-sbx-pod"} = Repo.get!(Sandbox, sandbox_id)
    assert Agent.get(asked, & &1) == 2
  end

  test "a cluster that refuses a disk or a pod starts nothing", %{run: run} do
    for refused <- ["persistentvolumeclaims", "pods"] do
      Req.Test.stub(Kube, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/version"} ->
            Req.Test.json(conn, %{"gitVersion" => "v1.33.4"})

          {"GET", "/api/v1/nodes"} ->
            Req.Test.json(conn, %{"items" => [FakeKube.node("pool-1", "8", "32Gi")]})

          {"POST", "/api/v1/namespaces/rail-sandboxes/" <> ^refused} ->
            conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "forbidden"})

          {"POST", _allowed} ->
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})
        end
      end)

      assert {:error, {:kube_api_error, 403, %{"message" => "forbidden"}}} =
               Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)
    end
  end

  test "a quantity reads as the API writes it" do
    assert KubeEngine.quantity("4") == 4.0
    assert KubeEngine.quantity("3920m") == 3.92
    assert KubeEngine.quantity("2k") == 2000.0
    assert KubeEngine.quantity("1M") == 1.0e6
    assert KubeEngine.quantity("1G") == 1.0e9
    assert KubeEngine.quantity("1T") == 1.0e12
    assert KubeEngine.quantity("1Ti") == 1024.0 ** 4
    assert KubeEngine.quantity("16Mi") == 16.0 * 1024 ** 2
    assert KubeEngine.quantity("lots") == 0
    assert KubeEngine.quantity(nil) == 0
  end
end
