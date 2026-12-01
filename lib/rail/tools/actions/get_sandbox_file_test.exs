defmodule Rail.Tools.Actions.GetSandboxFileTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Tools
  alias Rail.Tools.RunnerRegistry

  setup %{project: project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Get", description: "Sandbox file"})
    {:ok, task} = Pipeline.create_task(issue, :engineer)
    %{task: task}
  end

  test "reads a file in the task's sandbox over its socket, keeping no copy of it", %{task: task} do
    sandbox = running_sandbox(task.id)
    test_pid = self()

    # The runner's connection brings the file to where it is asked to.
    spawn(fn ->
      Registry.register(RunnerRegistry, sandbox.id, nil)
      send(test_pid, :registered)

      receive do
        {:transfer, from, ref, {:get_file, "/workspace/report.md", dest}} ->
          File.write!(dest, "# Report")
          send(test_pid, {:dest, dest})
          send(from, {ref, :ok})
      end

      receive(
        do: ({:transfer, from, ref, {:get_file, "/workspace/none.md", _dest}} -> send(from, {ref, {:error, :missing}}))
      )
    end)

    assert_receive :registered
    assert {:ok, "# Report"} = Tools.get_sandbox_file(task, "/workspace/report.md")
    assert_received {:dest, dest}
    refute File.exists?(dest)

    assert {:error, :missing} = Tools.get_sandbox_file(task, "/workspace/none.md")
  end

  test "reads nothing while the task's sandbox is not running", %{task: task} do
    assert {:error, :not_running} = Tools.get_sandbox_file(task, "/workspace/report.md")
  end
end
