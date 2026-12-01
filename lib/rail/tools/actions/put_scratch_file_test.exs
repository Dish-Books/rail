defmodule Rail.Tools.Actions.PutScratchFileTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Tools
  alias Rail.Tools.RunnerRegistry

  setup %{project: project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Put", description: "Scratch"})
    {:ok, task} = Pipeline.create_task(issue, :engineer)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    %{task: task}
  end

  test "writes Rail's copy and the sandbox's", %{task: task} do
    sandbox = running_sandbox(task.id)
    path = Path.join(task.scratch_path, "browser/driver.mjs")
    test_pid = self()

    spawn(fn ->
      Registry.register(RunnerRegistry, sandbox.id, nil)
      send(test_pid, :registered)

      receive do
        {:transfer, from, ref, {:put_files, files}} ->
          send(test_pid, {:put, files})
          send(from, {ref, :ok})
      end
    end)

    assert_receive :registered
    assert :ok = Tools.put_scratch_file(task, path, "export {}")
    assert File.read!(path) == "export {}"
    assert_received {:put, [%{path: ^path, data: "export {}", mode: 0o644}]}
  end

  test "keeps Rail's copy while the sandbox is not running, and writes nothing outside the folder", %{task: task} do
    path = Path.join(task.scratch_path, "browser/driver.mjs")
    assert {:error, :not_running} = Tools.put_scratch_file(task, path, "x")
    assert File.read!(path) == "x"

    assert {:error, :outside_scratch} = Tools.put_scratch_file(task, Path.dirname(task.scratch_path), "x")
  end
end
