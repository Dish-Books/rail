defmodule Rail.Tools.Actions.PutSandboxFilesTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Tools
  alias Rail.Tools.RunnerRegistry

  setup %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Put", description: "Sandbox files"})

    {:ok, task} = Pipeline.create_task(issue, :engineer)
    %{task: task}
  end

  test "writes files into the task's sandbox over its socket, and says what the runner said", %{task: task} do
    sandbox = running_sandbox(task.id)
    test_pid = self()
    files = [%{path: "/workspace/a.txt", data: "a", mode: 0o600}]

    spawn(fn ->
      Registry.register(RunnerRegistry, sandbox.id, nil)
      send(test_pid, :registered)
      receive(do: ({:transfer, from, ref, {:put_files, ^files}} -> send(from, {ref, :ok})))
      receive(do: ({:transfer, from, ref, {:put_files, _files}} -> send(from, {ref, {:error, "/etc/b: denied"}})))
    end)

    assert_receive :registered
    assert :ok = Tools.put_sandbox_files(task, files)
    assert {:error, "/etc/b: denied"} = Tools.put_sandbox_files(task, [%{path: "/etc/b", data: "b"}])
  end

  test "writes nothing while the task's sandbox is not running", %{task: task} do
    assert {:error, :not_running} = Tools.put_sandbox_files(task, [%{path: "/workspace/a.txt", data: "a"}])
  end
end
