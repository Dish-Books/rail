defmodule Rail.Tools.Utils.StartSandboxTest do
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Clients.Kube
  alias Rail.Tools.FollowerSupervisor
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  @moduletag :real_spawn

  setup {Req.Test, :verify_on_exit!}

  setup do
    expect_resize = fn pod ->
      Req.Test.expect(Kube, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert {"PATCH", "/api/v1/namespaces/rail-sandboxes/pods/#{pod}/resize"} == {conn.method, conn.request_path}
        assert ["application/merge-patch+json"] = Plug.Conn.get_req_header(conn, "content-type")
        send(self(), {:resize, pod, Jason.decode!(body)})
        Req.Test.json(conn, %{})
      end)
    end

    stub(FollowerSupervisor, :start_follower, fn _os_process -> {:ok, self()} end)
    stub(Rail.Git, :read_branch_file, fn _task, ".rail/sandbox.yml" -> {:error, :missing} end)

    tmp_dir = Path.join(System.tmp_dir!(), "start_sandbox_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(tmp_dir) end)
    key = "SBX#{System.unique_integer([:positive])}"

    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Pods",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        sandbox_image: "registry.test/pods:1"
      })

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        stage: :engineer,
        cli: :claude,
        name: "Engineer",
        model: "claude-pods",
        system_prompt: "Build it."
      })

    issue =
      %Issue{origin: :form}
      |> Issue.changeset(%{project_id: project.id, identifier: "#{key}-1", title: "Pods", state: :todo})
      |> Repo.insert!()

    task =
      %Task{}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          branch_name: "pods-1",
          checkout_path: Path.join(tmp_dir, "pods-1/repo"),
          scratch_path: Path.join(tmp_dir, "scratch")
        },
        project.id
      )
      |> Repo.insert!()

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    %{project: project, run: run, task: task, expect_resize: expect_resize}
  end

  test "a task with no sandbox gets one: a claim, and a pod asking for its command's CPUs and memory", %{run: run} do
    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert {"POST", "/api/v1/namespaces/rail-sandboxes/persistentvolumeclaims"} = {conn.method, conn.request_path}
      send(self(), {:claim, Jason.decode!(body)})
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})
    end)

    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert {"POST", "/api/v1/namespaces/rail-sandboxes/pods"} = {conn.method, conn.request_path}
      send(self(), {:pod, Jason.decode!(body)})
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-pod-x1"}})
    end)

    assert {:ok, %OsProcess{status: :running, sandbox_id: sandbox_id}} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 3, reserved_memory_gb: 8)

    volume = "rail-" <> (sandbox_id |> String.downcase() |> String.replace("_", "-"))

    assert %Sandbox{
             status: :starting,
             image: "registry.test/pods:1",
             volume: ^volume,
             container_id: "rail-pod-x1",
             reserved_cpus: 3,
             reserved_memory_gb: 8,
             token_hash: <<_hash::binary-32>> = token_hash,
             started_at: %DateTime{}
           } = Repo.get!(Sandbox, sandbox_id)

    assert_received {:claim, %{"metadata" => %{"name" => ^volume}}}

    assert_received {:pod,
                     %{
                       "spec" => %{
                         "resources" => %{"requests" => %{"cpu" => "3000m", "memory" => "8Gi"}},
                         "containers" => [
                           %{
                             "image" => "registry.test/pods:1",
                             "env" => env
                           }
                         ]
                       }
                     }}

    [hashed] = for %{"name" => "RAIL_SANDBOX_TOKEN", "value" => token} <- env, do: :crypto.hash(:sha256, token)
    assert ^hashed = token_hash
  end

  test "a task's next command joins the pod it has, resized to what runs in it together", %{
    run: run,
    expect_resize: expect_resize
  } do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{})))

    Req.Test.expect(
      Kube,
      &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-pod-x1"}}))
    )

    assert {:ok, %OsProcess{sandbox_id: sandbox_id}} = Tools.start_command_process(run, :setup, "./setup.sh")

    Req.Test.expect(Kube, fn conn ->
      assert {"GET", "/api/v1/namespaces/rail-sandboxes/pods/rail-pod-x1"} = {conn.method, conn.request_path}
      Req.Test.json(conn, %{"status" => %{"phase" => "Pending"}})
    end)

    expect_resize.("rail-pod-x1")

    assert {:ok, %OsProcess{sandbox_id: ^sandbox_id}} =
             Tools.start_command_process(run, :ci, "mix test", reserved_cpus: 4, reserved_memory_gb: 8)

    assert_received {:resize, "rail-pod-x1",
                     %{"spec" => %{"resources" => %{"requests" => %{"cpu" => "5000m", "memory" => "12Gi"}}}}}

    assert %Sandbox{reserved_cpus: 5, reserved_memory_gb: 12} = Repo.get!(Sandbox, sandbox_id)
  end

  test "a task whose pod went or failed gets a new one at once, the old one's sandbox stopped saying why", %{
    run: run,
    expect_resize: expect_resize
  } do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{})))

    Req.Test.expect(
      Kube,
      &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-pod-x1"}}))
    )

    assert {:ok, %OsProcess{sandbox_id: sandbox_id}} = Tools.start_command_process(run, :setup, "./setup.sh")

    for {answer, pod} <- [
          {&(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "not found"})), "rail-pod-x2"},
          {&Req.Test.json(&1, %{"status" => %{"phase" => "Failed", "reason" => "Evicted"}}), "rail-pod-x3"}
        ] do
      Req.Test.expect(Kube, answer)
      Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{})))
      Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(409) |> Req.Test.json(%{"message" => "already exists"})))
      Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => pod}})))
      expect_resize.(pod)

      assert {:ok, %OsProcess{sandbox_id: ^sandbox_id}} = Tools.start_command_process(run, :ci, "mix test")
      assert %Sandbox{status: :starting, container_id: ^pod, note: nil} = Repo.get!(Sandbox, sandbox_id)
    end
  end

  test "a task whose runner is connected joins its pod without asking the cluster", %{
    run: run,
    expect_resize: expect_resize
  } do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{})))

    Req.Test.expect(
      Kube,
      &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-pod-x1"}}))
    )

    assert {:ok, %OsProcess{sandbox_id: sandbox_id}} = Tools.start_command_process(run, :setup, "./setup.sh")
    {:ok, _owner} = Registry.register(Rail.Tools.RunnerRegistry, sandbox_id, nil)
    expect_resize.("rail-pod-x1")

    assert {:ok, %OsProcess{sandbox_id: ^sandbox_id}} = Tools.start_command_process(run, :ci, "mix test")
  end

  test "a cluster that can't say how a pod is keeps the task on it", %{run: run} do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{})))

    Req.Test.expect(
      Kube,
      &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-pod-x1"}}))
    )

    assert {:ok, %OsProcess{sandbox_id: sandbox_id}} = Tools.start_command_process(run, :setup, "./setup.sh")

    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(503) |> Req.Test.json(%{"message" => "down"})))
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(503) |> Req.Test.json(%{"message" => "down"})))
    assert {:ok, %OsProcess{sandbox_id: ^sandbox_id}} = Tools.start_command_process(run, :ci, "mix test")
    assert %Sandbox{container_id: "rail-pod-x1", reserved_cpus: 1, reserved_memory_gb: 4} = Repo.get!(Sandbox, sandbox_id)
  end

  test "a stopped sandbox gets a new pod on the claim it kept, and what its last pod said is cleared", %{
    run: run,
    expect_resize: expect_resize
  } do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{})))

    Req.Test.expect(
      Kube,
      &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-pod-x1"}}))
    )

    assert {:ok, %OsProcess{sandbox_id: sandbox_id}} = Tools.start_command_process(run, :setup, "./setup.sh")

    Sandbox
    |> Repo.get!(sandbox_id)
    |> Sandbox.changeset(%{status: :stopped, container_id: nil, note: "Its pod was gone."})
    |> Repo.update!()

    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(409) |> Req.Test.json(%{"message" => "already exists"})))

    Req.Test.expect(
      Kube,
      &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-pod-x2"}}))
    )

    expect_resize.("rail-pod-x2")

    assert {:ok, %OsProcess{sandbox_id: ^sandbox_id}} = Tools.start_command_process(run, :ci, "mix test")
    assert %Sandbox{status: :starting, container_id: "rail-pod-x2", note: nil} = Repo.get!(Sandbox, sandbox_id)
  end

  test "a project with no sandbox image starts nothing, and says where to set one", %{
    project: project,
    run: run,
    task: task
  } do
    Repo.update!(Ecto.Changeset.change(project, sandbox_image: nil))

    assert {:error, "Pods has no sandbox image, so nothing can run for it. Set one under Settings › Projects."} =
             Tools.start_command_process(run, :setup, "./setup.sh")

    assert [%OsProcess{status: :failed, ended_reason: :failed_to_start}] =
             Repo.all(from p in OsProcess, where: p.task_id == ^task.id)

    refute Repo.exists?(from s in Sandbox, where: s.task_id == ^task.id)
  end

  test "the containers the task's branch declares run beside its runner", %{run: run} do
    stub(Rail.Git, :read_branch_file, fn %Task{branch_name: "pods-1"}, ".rail/sandbox.yml" ->
      {:ok, "containers:\n  - name: postgres\n    image: postgres:17\n    ready: {tcp: 5432}\n"}
    end)

    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{})))

    Req.Test.expect(Kube, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(self(), {:pod, Jason.decode!(body)})
      conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-pod-x1"}})
    end)

    assert {:ok, %OsProcess{}} = Tools.start_command_process(run, :setup, "./setup.sh")

    assert_received {:pod,
                     %{
                       "spec" => %{
                         "initContainers" => [
                           %{"name" => "prepare"},
                           %{"name" => "browser"},
                           %{
                             "name" => "postgres",
                             "image" => "postgres:17",
                             "startupProbe" => %{"tcpSocket" => %{"port" => 5432}}
                           }
                         ]
                       }
                     }}
  end

  test "a .rail/sandbox.yml that can't be taken starts nothing, saying why", %{run: run, task: task} do
    stub(Rail.Git, :read_branch_file, fn _task, ".rail/sandbox.yml" -> {:ok, "containers: [nope"} end)

    assert {:error, ".rail/sandbox.yml is not valid YAML."} = Tools.start_command_process(run, :setup, "./setup.sh")
    assert [%Sandbox{status: :stopped, container_id: nil}] = Repo.all(from s in Sandbox, where: s.task_id == ^task.id)
  end

  test "a branch whose .rail/sandbox.yml can't be read starts nothing, saying why", %{run: run} do
    stub(Rail.Git, :read_branch_file, fn _task, ".rail/sandbox.yml" -> {:error, "fatal: not a git repository"} end)

    assert {:error, "Could not read .rail/sandbox.yml on the task's branch: fatal: not a git repository"} =
             Tools.start_command_process(run, :setup, "./setup.sh")
  end

  test "a pod the cluster refuses starts nothing, and says why as the cluster did", %{run: run, task: task} do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{})))
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "pods is forbidden"})))

    assert {:error, "403: pods is forbidden"} = Tools.start_command_process(run, :setup, "./setup.sh")

    assert [%OsProcess{status: :failed, ended_reason: :failed_to_start}] =
             Repo.all(from p in OsProcess, where: p.task_id == ^task.id)

    assert [%Sandbox{status: :stopped, container_id: nil}] = Repo.all(from s in Sandbox, where: s.task_id == ^task.id)
  end
end
