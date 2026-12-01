defmodule Rail.Tools.Actions.RunInSandboxTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.RunnerRegistry
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    # A role's prompt is read from the project's clone, which another test may have made, so reading it here
    # would spawn git: these see no prompt file on the default branch, as when there is no clone.
    stub(Rail.Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)

    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Seed"})
    {:ok, task} = Pipeline.create_task(issue, :review)

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :review_lead)

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    os_process =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: task.id,
        stream_path: Path.join(task.scratch_path, "stream.ndjson"),
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    %{task: task, os_process: os_process}
  end

  test "a process with no sandbox has nowhere to run it", %{os_process: os_process} do
    assert {:error, :not_running} = Tools.run_in_sandbox(os_process, "true")
  end

  describe "in a task's sandbox" do
    setup %{os_process: os_process, task: task} do
      sandbox =
        Repo.insert!(%Rail.Tools.Schemas.Sandbox{
          task_id: task.id,
          image: "rail-sandbox:latest",
          volume: "rail-run",
          status: :running,
          container_id: "rail-run-x1"
        })

      %{
        os_process: Repo.update!(OsProcess.changeset(os_process, %{sandbox_id: sandbox.id})),
        sandbox: sandbox
      }
    end

    test "runs through the runner, from the checkout's root, and lets the output go once read", %{
      os_process: os_process,
      sandbox: sandbox,
      task: %{checkout_path: checkout_path}
    } do
      test_pid = self()

      spawn(fn ->
        Registry.register(RunnerRegistry, sandbox.id, nil)
        send(test_pid, :registered)

        receive do
          {:follow, caller, id, 0, 0, exec} ->
            send(test_pid, {:exec, exec})
            send(caller, {:runner_data, id, 1, 0, "hel"})
            send(caller, {:runner_data, id, 1, 0, "hello\n"})
            send(caller, {:runner_data, id, 1, 0, "h"})
            send(caller, {:runner_exit, id, %{code: 3, oom: false, out: 6, err: 0}})
        end

        for _message <- 1..3, do: receive(do: (message -> send(test_pid, {:conn, message})))
      end)

      assert_receive :registered
      assert {:ok, %{output: "hello\n", exit_code: 3}} = Tools.run_in_sandbox(os_process, "echo hello; exit 3")

      assert_received {:exec,
                       %{
                         "cwd" => ^checkout_path,
                         "stderr" => "merge",
                         "argv" => ["timeout", "-k", "5", "120.0", "/bin/sh", "-c", "echo hello; exit 3"],
                         "env" => %{}
                       }}

      assert_receive {:conn, {:ack_proc, "exec_" <> _id, 1, 3}}
      assert_receive {:conn, {:ack_proc, "exec_" <> _id, 1, 6}}
      assert_receive {:conn, {:done, "exec_" <> _id}}
    end

    test "is refused with no runner connected, or one that loses the command", %{os_process: os_process, sandbox: sandbox} do
      assert {:error, :not_running} = Tools.run_in_sandbox(os_process, "true")
      test_pid = self()

      for reply <- [&{:runner_lost, &1}, &{:runner_down, &1}, &{:runner_failed, &1, "no checkout"}] do
        conn =
          spawn(fn ->
            Registry.register(RunnerRegistry, sandbox.id, nil)
            send(test_pid, :registered)
            receive(do: ({:follow, caller, id, _out, _err, _exec} -> send(caller, reply.(id))))
            receive(do: (:never -> :ok))
          end)

        assert_receive :registered
        assert {:error, :not_running} = Tools.run_in_sandbox(os_process, "true")
        Process.exit(conn, :kill)
        eventually(fn -> assert Rail.Tools.RunnerSocket.whereis(sandbox.id) == nil end)
      end
    end

    # A seed is a script the branch wrote, so what it prints is not to be trusted to be text.
    test "output that is not UTF-8 comes back readable", %{os_process: os_process, sandbox: sandbox} do
      test_pid = self()

      spawn(fn ->
        Registry.register(RunnerRegistry, sandbox.id, nil)
        send(test_pid, :registered)

        receive do
          {:follow, caller, id, 0, 0, _exec} ->
            send(caller, {:runner_data, id, 1, 0, "a\xFFb"})
            send(caller, {:runner_exit, id, %{code: 0, oom: false, out: 3, err: 0}})
        end

        receive(do: (:never -> :ok))
      end)

      assert_receive :registered
      assert {:ok, %{output: "a\uFFFDb", exit_code: 0}} = Tools.run_in_sandbox(os_process, ~s(printf 'a\\377b'))
    end

    test "a command past its limit is killed", %{os_process: os_process, sandbox: sandbox} do
      test_pid = self()

      spawn(fn ->
        Registry.register(RunnerRegistry, sandbox.id, nil)
        send(test_pid, :registered)
        receive(do: ({:follow, _caller, _id, _out, _err, _exec} -> :ok))
        receive(do: (message -> send(test_pid, {:conn, message})))
      end)

      assert_receive :registered
      assert {:error, :timeout} = Tools.run_in_sandbox(os_process, "sleep 9", timeout_ms: 20)
      assert_receive {:conn, {:signal, "exec_" <> _id, "KILL"}}
    end
  end
end
