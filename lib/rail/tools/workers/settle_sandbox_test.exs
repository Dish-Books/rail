defmodule Rail.Tools.Workers.SettleSandboxTest do
  use Rail.DataCase, async: false
  use Oban.Testing, repo: Rail.Repo

  import ExUnit.CaptureLog
  import Rail.Tools.Utils.ResizeSandbox

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools.Clients.Kube
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Workers.SettleSandbox

  @moduletag :real_spawn

  setup {Req.Test, :verify_on_exit!}

  setup do
    stub(Rail.Git, :sync_checkout, fn _task -> :ok end)
    key = "SET#{System.unique_integer([:positive])}"

    project =
      %Project{}
      |> Project.changeset(%{
        name: "Settle",
        github_repo: "org/#{key}",
        github_installation_id: System.unique_integer([:positive]),
        key: key,
        default_branch: "main"
      })
      |> Repo.insert!()

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        cli: :claude,
        stage: :engineer,
        name: "Engineer",
        model: "claude-settle",
        system_prompt: "Build it."
      })

    sandbox = fn attrs ->
      name = "t#{System.unique_integer([:positive])}"

      issue =
        %Issue{origin: :form}
        |> Issue.changeset(%{project_id: project.id, identifier: "#{key}-#{name}", title: name, state: :todo})
        |> Repo.insert!()

      task =
        %Task{}
        |> Task.changeset(
          %{
            issue_id: issue.id,
            stage: :engineer,
            branch_name: name,
            checkout_path: "/tmp/#{name}/repo",
            scratch_path: "/tmp/#{name}/scratch"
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
            reserved_cpus: 2,
            reserved_memory_gb: 8,
            started_at: DateTime.utc_now()
          },
          attrs
        )
      )
    end

    process = fn %Sandbox{} = sandbox, status, attrs ->
      {:ok, run} =
        Pipeline.create_run(%{
          task_id: sandbox.task_id,
          role_id: role.id,
          status: :running,
          started_at: DateTime.utc_now()
        })

      Repo.insert!(
        struct(
          %OsProcess{
            run_id: run.id,
            task_id: sandbox.task_id,
            sandbox_id: sandbox.id,
            kind: :agent,
            stream_path: "/tmp/#{run.id}.ndjson",
            status: status,
            started_at: DateTime.utc_now()
          },
          attrs
        )
      )
    end

    expect_resize = fn ->
      Req.Test.expect(Kube, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(self(), {:resize, conn.method, conn.request_path, Jason.decode!(body)})
        Req.Test.json(conn, %{})
      end)
    end

    %{sandbox: sandbox, process: process, expect_resize: expect_resize}
  end

  test "a command's end settles its sandbox now and again once its idle time has passed" do
    assert :ok = SettleSandbox.enqueue("sbx_settle")
    assert :ok = SettleSandbox.enqueue(nil)

    assert [%{scheduled_at: now}, %{scheduled_at: later}] =
             [worker: SettleSandbox, args: %{sandbox_id: "sbx_settle"}]
             |> all_enqueued()
             |> Enum.sort_by(& &1.scheduled_at, DateTime)

    assert DateTime.diff(later, now, :second) in 30..32
  end

  test "a pod with nothing run for its idle time is stopped, keeping its claim", %{sandbox: sandbox, process: process} do
    long_ago = DateTime.shift(DateTime.utc_now(), minute: -1)
    idle = sandbox.(%{started_at: long_ago, ready_at: long_ago})
    process.(idle, :finished, %{ended_at: long_ago})

    Req.Test.expect(Kube, fn conn ->
      assert {"DELETE", "/api/v1/namespaces/rail-sandboxes/pods/" <> _pod} = {conn.method, conn.request_path}
      Req.Test.json(conn, %{})
    end)

    assert :ok = perform_job(SettleSandbox, %{sandbox_id: idle.id})
    assert %Sandbox{status: :stopped, container_id: nil} = Repo.reload!(idle)
  end

  test "a pod whose last command ended moments ago is kept for the next one", %{sandbox: sandbox, process: process} do
    long_ago = DateTime.shift(DateTime.utc_now(), minute: -1)
    just_used = sandbox.(%{started_at: long_ago})
    process.(just_used, :finished, %{ended_at: DateTime.utc_now()})

    assert :ok = perform_job(SettleSandbox, %{sandbox_id: just_used.id})
    assert %Sandbox{status: :running} = Repo.reload!(just_used)
  end

  test "a pod still running commands is resized to what they ask for together", %{
    sandbox: sandbox,
    process: process,
    expect_resize: expect_resize
  } do
    %Sandbox{container_id: pod} = busy = sandbox.(%{})
    process.(busy, :running, %{reserved_cpus: 0.5, reserved_memory_gb: 2})
    process.(busy, :starting, %{reserved_cpus: 0.5, reserved_memory_gb: 2})
    process.(busy, :finished, %{reserved_cpus: 4, reserved_memory_gb: 8, ended_at: DateTime.utc_now()})
    expect_resize.()

    assert :ok = perform_job(SettleSandbox, %{sandbox_id: busy.id})

    assert_received {:resize, "PATCH", path,
                     %{"spec" => %{"resources" => %{"requests" => %{"cpu" => "1000m", "memory" => "4Gi"}}}}}

    assert path == "/api/v1/namespaces/rail-sandboxes/pods/#{pod}/resize"
    assert %Sandbox{reserved_cpus: 1, reserved_memory_gb: 4} = Repo.reload!(busy)
  end

  test "a stopped or missing sandbox is left alone", %{sandbox: sandbox} do
    stopped = sandbox.(%{status: :stopped, container_id: nil})

    assert :ok = perform_job(SettleSandbox, %{sandbox_id: stopped.id})
    assert :ok = perform_job(SettleSandbox, %{sandbox_id: "sbx_gone"})
    assert %Sandbox{status: :stopped} = Repo.reload!(stopped)
  end

  describe "resizing" do
    test "a pod already asking for what runs in it is not resized, and one with nothing running keeps its size", %{
      sandbox: sandbox,
      process: process
    } do
      matching = sandbox.(%{reserved_cpus: 2, reserved_memory_gb: 8})
      process.(matching, :running, %{reserved_cpus: 2, reserved_memory_gb: 8})
      empty = sandbox.(%{})

      assert :ok = resize_sandbox(matching)
      assert :ok = resize_sandbox(empty)
      assert :ok = resize_sandbox(%Sandbox{container_id: nil})
    end

    test "a command that asks for nothing counts as one CPU and 4 GB", %{
      sandbox: sandbox,
      process: process,
      expect_resize: expect_resize
    } do
      unsized = sandbox.(%{reserved_cpus: nil, reserved_memory_gb: nil})
      process.(unsized, :running, %{})
      expect_resize.()

      assert :ok = resize_sandbox(unsized)

      assert_received {:resize, "PATCH", _path,
                       %{"spec" => %{"resources" => %{"requests" => %{"cpu" => "1000m", "memory" => "4Gi"}}}}}
    end

    test "a resize the cluster refuses keeps what the pod asked for, to try again", %{
      sandbox: sandbox,
      process: process
    } do
      refused = sandbox.(%{})
      process.(refused, :running, %{reserved_cpus: 4, reserved_memory_gb: 8})

      Req.Test.expect(
        Kube,
        &(&1 |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "pods \"x\" is forbidden"}))
      )

      log = capture_log(fn -> assert :ok = resize_sandbox(refused) end)

      assert log =~ "Could not resize #{refused.container_id}: 403: pods \"x\" is forbidden"
      assert %Sandbox{reserved_cpus: 2, reserved_memory_gb: 8} = Repo.reload!(refused)
    end
  end
end
