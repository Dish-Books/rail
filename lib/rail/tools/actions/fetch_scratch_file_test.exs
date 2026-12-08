defmodule Rail.Tools.Actions.FetchScratchFileTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Tools
  alias Rail.Tools.RunnerRegistry

  setup %{project: project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Fetch", description: "Scratch"})
    {:ok, task} = Pipeline.create_task(issue, :engineer)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    %{task: task}
  end

  test "brings what the agent wrote in the sandbox's scratch folder to the same path in Rail's", %{task: task} do
    sandbox = running_sandbox(task.id)
    path = Path.join(task.scratch_path, "design/plan-a.html")
    test_pid = self()

    spawn(fn ->
      Registry.register(RunnerRegistry, sandbox.id, nil)
      send(test_pid, :registered)

      receive do
        {:transfer, from, ref, {:get_file, ^path, ^path}} ->
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, "<main>")
          send(from, {ref, :ok})
      end

      receive(do: ({:transfer, from, ref, {:get_file, ^path, ^path}} -> send(from, {ref, {:error, :missing}})))
    end)

    assert_receive :registered
    assert :ok = Tools.fetch_scratch_file(task, path)
    assert File.read!(path) == "<main>"

    assert {:error, :missing} = Tools.fetch_scratch_file(task, path)
    assert File.read!(path) == "<main>"
  end

  test "fetches nothing while the sandbox is not running, nor from outside the scratch folder", %{task: task} do
    assert {:error, :not_running} = Tools.fetch_scratch_file(task, Path.join(task.scratch_path, "qa/log.txt"))
    assert {:error, :outside_scratch} = Tools.fetch_scratch_file(task, "/etc/passwd")
  end
end
