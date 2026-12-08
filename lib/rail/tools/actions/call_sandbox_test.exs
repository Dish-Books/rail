defmodule Rail.Tools.Actions.CallSandboxTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Tools
  alias Rail.Tools.RunnerRegistry
  alias Rail.Tools.Schemas.Sandbox

  setup %{project: project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Call", description: "Sandbox"})
    {:ok, task} = Pipeline.create_task(issue, :engineer)
    %{task: task}
  end

  test "calls the runner of the task's running sandbox, and waits no longer than it is asked to", %{task: task} do
    sandbox = running_sandbox(task.id)
    test_pid = self()

    conn =
      spawn(fn ->
        Registry.register(RunnerRegistry, sandbox.id, nil)
        send(test_pid, :registered)
        receive(do: ({:call, from, ref, "sync", %{"x" => 1}} -> send(from, {ref, {:ok, %{"head" => "abc"}}})))
        receive(do: ({:call, _from, _ref, "slow", _params} -> receive(do: (:never -> :ok))))
      end)

    assert_receive :registered
    assert {:ok, %{"head" => "abc"}} = Tools.call_sandbox(task, "sync", %{"x" => 1})
    assert {:error, :timeout} = Tools.call_sandbox(task, "slow", %{}, timeout: 10)
    Process.exit(conn, :kill)
  end

  test "is not running while the task's sandbox has not checked the task out", %{task: task} do
    assert {:error, :not_running} = Tools.call_sandbox(task, "sync", %{})

    task.id |> running_sandbox() |> Sandbox.changeset(%{status: :starting}) |> Repo.update!()
    assert {:error, :not_running} = Tools.call_sandbox(task, "sync", %{})
  end
end
