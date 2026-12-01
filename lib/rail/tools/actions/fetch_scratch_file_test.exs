defmodule Rail.Tools.Actions.FetchScratchFileTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools

  setup do
    scratch = Path.join(System.tmp_dir!(), "fetch_scratch_#{System.unique_integer([:positive])}")
    File.mkdir_p!(scratch)
    on_exit(fn -> File.rm_rf(scratch) end)
    %{task: %Task{id: "tsk_fetch", scratch_path: scratch}}
  end

  test "brings what the agent wrote in the sandbox's scratch folder into Rail's", %{task: task} do
    stub(Rail, :sandbox_runtime, fn -> :docker end)
    path = Path.join(task.scratch_path, "design/plan-a.html")

    expect(Tools, :call_sandbox, fn ^task, "read", %{"path" => ^path}, [] ->
      {:ok, %{"data" => Base.encode64("<main>")}}
    end)

    assert :ok = Tools.fetch_scratch_file(task, path)
    assert File.read!(path) == "<main>"

    expect(Tools, :call_sandbox, fn ^task, "read", _params, [] -> {:ok, %{"missing" => true}} end)
    assert {:error, :missing} = Tools.fetch_scratch_file(task, path)
    assert File.read!(path) == "<main>"

    expect(Tools, :call_sandbox, fn ^task, "read", _params, [] -> {:error, :not_running} end)
    assert {:error, :not_running} = Tools.fetch_scratch_file(task, path)
  end

  test "beside Rail the folder is the same, and a path outside it is never fetched", %{task: task} do
    reject(Tools, :call_sandbox, 4)
    assert :ok = Tools.fetch_scratch_file(task, Path.join(task.scratch_path, "qa/log.txt"))
    assert {:error, :outside_scratch} = Tools.fetch_scratch_file(task, "/etc/passwd")
  end
end
