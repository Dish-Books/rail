defmodule Rail.Tools.Actions.PutScratchFileTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools

  setup do
    scratch = Path.join(System.tmp_dir!(), "put_scratch_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(scratch) end)
    %{task: %Task{id: "tsk_put", scratch_path: scratch}}
  end

  test "writes Rail's copy, and the sandbox's while one runs", %{task: task} do
    stub(Rail, :sandbox_runtime, fn -> :docker end)
    path = Path.join(task.scratch_path, "browser/driver.mjs")
    data = Base.encode64("export {}")

    expect(Tools, :call_sandbox, fn ^task,
                                    "write",
                                    %{"files" => [%{"path" => ^path, "data" => ^data, "mode" => 0o644}]},
                                    [platform: :ios] ->
      {:ok, %{}}
    end)

    assert :ok = Tools.put_scratch_file(task, path, "export {}", platform: :ios)
    assert File.read!(path) == "export {}"

    expect(Tools, :call_sandbox, fn ^task, "write", _params, [] -> {:error, :not_running} end)
    assert {:error, :not_running} = Tools.put_scratch_file(task, path, "export {}")
  end

  test "beside Rail writes the one folder there is, and nothing outside it", %{task: task} do
    reject(Tools, :call_sandbox, 4)
    path = Path.join(task.scratch_path, "browser/driver.mjs")
    assert :ok = Tools.put_scratch_file(task, path, "x")
    assert File.read!(path) == "x"
    assert {:error, :outside_scratch} = Tools.put_scratch_file(task, "/tmp/elsewhere", "x")
  end
end
