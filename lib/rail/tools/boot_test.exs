defmodule Rail.Tools.BootTest do
  use Rail.DataCase, async: false

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools.Boot
  alias Rail.Tools.Clients.Kube
  alias Rail.Tools.FollowerRegistry
  alias Rail.Tools.FollowerSupervisor
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  setup do
    tmp_dir = Path.join(System.tmp_dir!(), "boot_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)
    stub(Rail.Git, :sync_checkout, fn _task -> :ok end)

    project =
      %Project{}
      |> Project.changeset(%{
        name: "Boot Project",
        github_repo: "org/boot-#{System.unique_integer([:positive])}",
        github_installation_id: System.unique_integer([:positive]),
        key: "BOO",
        default_branch: "main"
      })
      |> Repo.insert!()

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        cli: :claude,
        stage: :triage,
        name: "boot role",
        model: "claude-opus-5-5",
        system_prompt: "You are the triager."
      })

    sandbox = fn name, attrs ->
      issue =
        %Issue{origin: :form}
        |> Issue.changeset(%{project_id: project.id, identifier: "BOO-#{name}", title: name, state: :todo})
        |> Repo.insert!()

      task =
        %Task{}
        |> Task.changeset(
          %{
            issue_id: issue.id,
            stage: :engineer,
            branch_name: name,
            checkout_path: Path.join(tmp_dir, "#{name}/repo"),
            scratch_path: Path.join(tmp_dir, "#{name}/scratch")
          },
          project.id
        )
        |> Repo.insert!()

      Repo.insert!(
        struct(
          %Sandbox{
            task_id: task.id,
            image: "registry.test/app:1",
            volume: "rail-#{name}",
            status: :running,
            container_id: "pod-#{name}",
            started_at: DateTime.utc_now()
          },
          attrs
        )
      )
    end

    process = fn %Sandbox{} = sandbox, kind, status ->
      {:ok, run} =
        Pipeline.create_run(%{
          task_id: sandbox.task_id,
          role_id: role.id,
          status: :running,
          started_at: DateTime.utc_now()
        })

      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: sandbox.task_id,
        sandbox_id: sandbox.id,
        kind: kind,
        stream_path: Path.join(tmp_dir, "#{run.id}.ndjson"),
        status: status,
        started_at: DateTime.utc_now()
      })
    end

    %{process: process, project: project, role: role, sandbox: sandbox, tmp_dir: tmp_dir}
  end

  describe "adopting processes" do
    test "a process whose sandbox has a pod is handed to a Follower, which resumes it", %{
      process: process,
      sandbox: sandbox
    } do
      follower = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(follower, :kill) end)
      %OsProcess{id: id} = live = process.(sandbox.("live", %{}), :agent, :running)
      expect(FollowerSupervisor, :start_follower, fn %OsProcess{id: ^id} -> {:ok, follower} end)

      assert [{:adopted_live, %OsProcess{id: ^id}, ^follower}] = Boot.reconcile()
      assert %OsProcess{status: :running} = Repo.reload!(live)
    end

    test "a process that has a Follower already is left to it", %{process: process, sandbox: sandbox} do
      %OsProcess{id: id} = process.(sandbox.("followed", %{}), :agent, :running)
      test_pid = self()

      following =
        spawn(fn ->
          {:ok, _owner} = Registry.register(FollowerRegistry, id, nil)
          send(test_pid, :registered)
          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(following, :kill) end)
      assert_receive :registered
      reject(FollowerSupervisor, :start_follower, 1)

      assert [{:already_following, %OsProcess{id: ^id}, ^following}] = Boot.reconcile()
    end

    test "a process its Follower settles while the pass runs is left as it is", %{process: process, sandbox: sandbox} do
      %OsProcess{id: id} = settling = process.(sandbox.("settling", %{}), :agent, :running)
      reject(FollowerSupervisor, :start_follower, 1)

      stub(Registry, :lookup, fn
        FollowerRegistry, ^id ->
          Repo.update!(OsProcess.changeset(settling, %{status: :finished, exit_code: 0}))
          []

        registry, key ->
          call_original(Registry, :lookup, [registry, key])
      end)

      assert [{:already_settled, %OsProcess{id: ^id}}] = Boot.reconcile()
      assert %OsProcess{status: :finished, exit_code: 0} = Repo.reload!(settling)
    end

    test "an agent whose pod went while Rail was away settles from what its Follower logged", %{
      process: process,
      sandbox: sandbox
    } do
      %OsProcess{id: id, run_id: run_id} =
        process.(sandbox.("away", %{status: :stopped, container_id: nil}), :agent, :running)

      result =
        ~s({"type":"result","subtype":"success","session_id":"sess-away","usage":{"input_tokens":150,"output_tokens":75}})

      Pipeline.append_run_events(run_id, id, [~s({"type":"system","session_id":"sess-away"}), result])
      Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run_id}")

      assert [{:adopted_dead, %OsProcess{id: ^id, status: :adopted_dead, ended_reason: :finished}}] = Boot.reconcile()

      assert {:ok,
              %Run{
                status: :finished,
                exit_code: 0,
                error: nil,
                conversation_id: "sess-away",
                usage: %Run.Usage{input_tokens: 150, output_tokens: 75}
              }} = Pipeline.get_run(run_id)

      assert_receive {:os_process_finished, %OsProcess{id: ^id}, %{exit_code: 0}}
    end

    test "an agent that ended on an error while Rail was away says so", %{process: process, sandbox: sandbox} do
      %OsProcess{id: id, run_id: run_id} = process.(sandbox.("erred", %{status: :ended}), :agent, :running)
      Pipeline.append_run_events(run_id, id, [~s({"type":"result","subtype":"error_max_turns","is_error":true})])

      assert [{:adopted_dead, %OsProcess{id: ^id}}] = Boot.reconcile()
      assert {:ok, %Run{exit_code: -1, error: "claude reported error_max_turns"}} = Pipeline.get_run(run_id)
    end

    test "an agent that hit its account's usage limit while Rail was away hands the limit on", %{
      process: process,
      sandbox: sandbox
    } do
      %OsProcess{id: id, run_id: run_id} = process.(sandbox.("limited", %{status: :ended}), :agent, :running)

      Pipeline.append_run_events(run_id, id, [
        ~s({"type":"result","subtype":"success","is_error":true,"api_error":"usage_limit_reached"})
      ])

      Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run_id}")

      assert [{:adopted_dead, %OsProcess{id: ^id}}] = Boot.reconcile()
      assert_receive {:os_process_finished, %OsProcess{id: ^id}, %{usage_limit: %{type: nil, resets_at: nil}}}
    end

    test "an agent that ended with no result while Rail was away is a failure", %{process: process, sandbox: sandbox} do
      %OsProcess{id: id, run_id: run_id} = process.(sandbox.("cut", %{status: :stopped}), :agent, :running)
      Pipeline.append_run_events(run_id, id, [~s({"type":"system","session_id":"sess-cut"})])

      assert [{:adopted_dead, %OsProcess{id: ^id}}] = Boot.reconcile()
      error = "#{id} ended while Rail was not watching it, without reporting a result."
      assert {:ok, %Run{status: :finished, exit_code: -1, error: ^error}} = Pipeline.get_run(run_id)
    end

    test "a command that ended while Rail was away never said how it exited", %{process: process, sandbox: sandbox} do
      %OsProcess{id: id} = process.(sandbox.("command", %{status: :stopped}), :check, :running)
      Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{Repo.get!(OsProcess, id).run_id}")

      assert [{:adopted_dead, %OsProcess{id: ^id, exit_code: -1}}] = Boot.reconcile()

      assert_receive {:os_process_finished, %OsProcess{id: ^id},
                      %{exit_code: -1, error: "Ended while Rail was not watching it, without recording how it exited."}}
    end

    test "a process with no sandbox yet fails once it has been starting too long, and not before", %{
      role: role,
      sandbox: sandbox
    } do
      %Sandbox{task_id: task_id} = sandbox.("stalled", %{})
      ago = DateTime.shift(DateTime.utc_now(), second: -70)

      {:ok, run} = Pipeline.create_run(%{task_id: task_id, role_id: role.id, status: :starting, started_at: ago})

      %OsProcess{id: id} =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: task_id,
          stream_path: "/dev/null",
          status: :starting,
          started_at: ago
        })

      assert [{:still_starting, %OsProcess{id: ^id}}] = Boot.reconcile(timeout_seconds: 120)
      assert [{:failed_starting, %OsProcess{id: ^id, status: :finished}}] = Boot.reconcile(timeout_seconds: 60)
      assert {:ok, %Run{status: :finished, exit_code: -1, error: "Start timed out" <> _rest}} = Pipeline.get_run(run.id)
    end

    test "ignores a process that has already finished", %{process: process, sandbox: sandbox} do
      process.(sandbox.("done", %{}), :agent, :finished)
      assert Boot.reconcile() == []
    end
  end

  test "start_link/1 stays out of the tree while adoption on boot is off" do
    assert Boot.start_link([]) == :ignore
  end

  test "start_link/1 reconciles as a task when adoption on boot is enabled" do
    stub(Rail, :adopt_on_boot?, fn -> true end)

    {:ok, pid} = Boot.start_link([])
    assert is_pid(pid)

    eventually(fn -> refute Process.alive?(pid) end)
  end

  describe "bringing sandboxes in line with their pods" do
    @describetag :real_spawn

    setup do
      Req.Test.verify_on_exit!()
      :ok
    end

    test "a pod no live sandbox owns is deleted, unless it is young enough to be one starting now" do
      old = DateTime.utc_now() |> DateTime.shift(hour: -1) |> DateTime.to_iso8601()
      young = DateTime.to_iso8601(DateTime.utc_now())

      pods = [
        %{"metadata" => %{"name" => "pod-stray", "creationTimestamp" => old}},
        %{"metadata" => %{"name" => "pod-starting", "creationTimestamp" => young}},
        %{"metadata" => %{"name" => "pod-unread", "creationTimestamp" => "soon"}},
        %{"metadata" => %{"name" => "pod-ageless"}}
      ]

      Req.Test.expect(Kube, &Req.Test.json(&1, %{"items" => pods}))
      test_pid = self()

      Req.Test.expect(Kube, 3, fn %{method: "DELETE", request_path: "/api/v1/namespaces/rail-sandboxes/pods/" <> name} =
                                    conn ->
        send(test_pid, {:deleted, name})
        Req.Test.json(conn, %{})
      end)

      Boot.reconcile()

      for name <- ["pod-stray", "pod-unread", "pod-ageless"], do: assert_received({:deleted, ^name})
      refute_received {:deleted, "pod-starting"}
    end

    test "a sandbox whose pod is gone is stopped, keeping its claim, and says why", %{sandbox: sandbox} do
      gone = sandbox.("gone", %{})
      Req.Test.expect(Kube, &Req.Test.json(&1, %{"items" => []}))

      Req.Test.expect(Kube, fn conn ->
        assert {"DELETE", "/api/v1/namespaces/rail-sandboxes/pods/pod-gone"} = {conn.method, conn.request_path}
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{})
      end)

      Boot.reconcile()

      assert %Sandbox{
               status: :stopped,
               container_id: nil,
               token_hash: nil,
               note: "Its pod was gone.",
               volume: "rail-gone"
             } =
               Repo.reload!(gone)
    end

    test "a sandbox whose pod failed is stopped, saying why", %{sandbox: sandbox} do
      failed = sandbox.("failed", %{})
      pod = %{"metadata" => %{"name" => "pod-failed"}, "status" => %{"phase" => "Failed", "reason" => "Evicted"}}
      Req.Test.expect(Kube, &Req.Test.json(&1, %{"items" => [pod]}))
      Req.Test.expect(Kube, &Req.Test.json(&1, %{}))

      Boot.reconcile()

      assert %Sandbox{status: :stopped, note: "Its pod failed: Evicted"} = Repo.reload!(failed)
    end

    test "a pod waiting for room says so in its runs' logs, once each time why changes", %{
      process: process,
      sandbox: sandbox
    } do
      waiting = sandbox.("waiting", %{status: :starting})
      %OsProcess{run_id: run_id} = process.(waiting, :setup, :running)

      held = fn why ->
        %{
          "metadata" => %{"name" => "pod-waiting"},
          "status" => %{
            "phase" => "Pending",
            "conditions" => [%{"type" => "PodScheduled", "status" => "False", "message" => why}]
          }
        }
      end

      follower = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(follower, :kill) end)
      stub(FollowerSupervisor, :start_follower, fn _os_process -> {:ok, follower} end)

      for why <- [
            "0/4 nodes are available: Insufficient memory.",
            "0/4 nodes are available: Insufficient memory.",
            "Scaling up."
          ] do
        Req.Test.expect(Kube, &Req.Test.json(&1, %{"items" => [held.(why)]}))
        Boot.reconcile()
      end

      assert %Sandbox{status: :starting, note: "Scaling up."} = Repo.reload!(waiting)

      assert [
               "[rail] Its sandbox's pod is waiting: 0/4 nodes are available: Insufficient memory.",
               "[rail] Its sandbox's pod is waiting: Scaling up."
             ] = run_id |> then(&Repo.get!(Run, &1)) |> Pipeline.list_run_events() |> Enum.map(& &1.line)
    end

    test "a pod that has run nothing for a while is stopped, and one in use or just started is kept", %{
      process: process,
      sandbox: sandbox
    } do
      long_ago = DateTime.shift(DateTime.utc_now(), hour: -1)
      idle = sandbox.("idle", %{started_at: long_ago, ready_at: long_ago})
      busy = sandbox.("busy", %{started_at: long_ago, reserved_cpus: 1, reserved_memory_gb: 4})
      fresh = sandbox.("fresh", %{})
      process.(busy, :setup, :running)

      follower = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(follower, :kill) end)
      stub(FollowerSupervisor, :start_follower, fn _os_process -> {:ok, follower} end)

      running = fn name ->
        %{
          "metadata" => %{"name" => name},
          "status" => %{
            "phase" => "Running",
            "containerStatuses" => [%{"name" => "runner", "state" => %{"running" => %{}}}]
          }
        }
      end

      Req.Test.expect(Kube, &Req.Test.json(&1, %{"items" => Enum.map(["pod-idle", "pod-busy", "pod-fresh"], running)}))

      Req.Test.expect(Kube, fn conn ->
        assert {"DELETE", "/api/v1/namespaces/rail-sandboxes/pods/pod-idle"} = {conn.method, conn.request_path}
        Req.Test.json(conn, %{})
      end)

      Boot.reconcile()

      assert %Sandbox{status: :stopped, note: nil} = Repo.reload!(idle)
      assert %Sandbox{status: :running} = Repo.reload!(busy)
      assert %Sandbox{status: :running} = Repo.reload!(fresh)
    end

    test "a pass's pod is its pass's to end", %{project: project} do
      backend = Repo.get!(Backend, "bkd_test_seed")

      pass =
        %Sandbox{project_id: project.id, backend_id: backend.id}
        |> Sandbox.pass_changeset(%{image: "app:1", status: :running, container_id: "pod-pass"})
        |> Repo.insert!()

      Req.Test.expect(Kube, &Req.Test.json(&1, %{"items" => [%{"metadata" => %{"name" => "pod-pass"}}]}))

      Boot.reconcile()

      assert %Sandbox{status: :running, container_id: "pod-pass"} = Repo.reload!(pass)
    end

    test "a cluster that can't be listed changes nothing", %{sandbox: sandbox} do
      kept = sandbox.("kept", %{})
      Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(503) |> Req.Test.json(%{"message" => "down"})))

      Boot.reconcile()

      assert %Sandbox{status: :running, container_id: "pod-kept"} = Repo.reload!(kept)
    end

    test "as Rail boots, a pass's pod older than this BEAM is ended, and a newer one kept", %{project: project} do
      backend = Repo.get!(Backend, "bkd_test_seed")
      {up_ms, _since_last_call} = :erlang.statistics(:wall_clock)

      [cut_off, newer] =
        for {name, inserted_at} <- [
              {"pod-cut-off", DateTime.add(DateTime.utc_now(), -up_ms - 60_000, :millisecond)},
              {"pod-newer", DateTime.utc_now()}
            ] do
          %Sandbox{project_id: project.id, backend_id: backend.id, inserted_at: inserted_at}
          |> Sandbox.pass_changeset(%{image: "app:1", status: :running, container_id: name})
          |> Repo.insert!()
        end

      Req.Test.expect(Kube, fn conn ->
        assert {"DELETE", "/api/v1/namespaces/rail-sandboxes/pods/pod-cut-off"} = {conn.method, conn.request_path}
        Req.Test.json(conn, %{})
      end)

      pods = [%{"metadata" => %{"name" => "pod-newer"}}]
      Req.Test.expect(Kube, &Req.Test.json(&1, %{"items" => pods}))

      Boot.reconcile(boot: true)

      assert %Sandbox{status: :ended, container_id: nil, ended_at: %DateTime{}} = Repo.reload!(cut_off)
      assert %Sandbox{status: :running} = Repo.reload!(newer)
    end
  end
end
