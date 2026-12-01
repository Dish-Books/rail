defmodule Rail.Git.Actions.CopyEnvFileTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Tools

  setup do
    %{checkout: checkout} = context = create_task_checkout(project: [setup_script: "bin/setup"])

    # The checkout stands in for the sandbox's, its files crossing as the runner's get and put channels carry them.
    stub(Tools, :get_sandbox_file, fn %{checkout_path: ^checkout}, path ->
      case File.read(path) do
        {:error, :enoent} -> {:error, :missing}
        read -> read
      end
    end)

    stub(Tools, :put_sandbox_files, fn %{checkout_path: ^checkout}, files ->
      Enum.each(files, &File.write!(&1.path, &1.data))
    end)

    context
  end

  test "a checkout with no .env of its own gets the clone's lines between Rail's markers, ignored by git", %{
    project: project,
    task: task,
    checkout: checkout
  } do
    File.write!(Path.join(project.clone_path, ".env"), "# A comment\n\nFOO=bar\n")

    assert :ok = Git.copy_env_file(project, task)

    assert File.read!(Path.join(checkout, ".env")) == """
           # >>> Rail: the project's .env, rewritten on every save >>>
           # A comment
           FOO=bar
           # <<< Rail: the project's .env <<<
           """

    assert git!(checkout, ["status", "--porcelain"]) == ""
  end

  test "a checkout's own lines are kept below the block, unless they set what the project's do", %{
    project: project,
    task: task,
    checkout: checkout
  } do
    File.write!(Path.join(project.clone_path, ".env"), "FOO=bar\n")
    File.write!(Path.join(checkout, ".env"), "PORT=4100\nexport FOO=mine\n")

    assert :ok = Git.copy_env_file(project, task)
    assert :ok = Git.copy_env_file(project, task)

    assert File.read!(Path.join(checkout, ".env")) == """
           # >>> Rail: the project's .env, rewritten on every save >>>
           FOO=bar
           # <<< Rail: the project's .env <<<
           PORT=4100
           """
  end

  test "a clone with no .env gives the checkout none", %{project: project, task: task, checkout: checkout} do
    reject(&Tools.get_sandbox_file/2)

    assert :ok = Git.copy_env_file(project, task)
    refute File.exists?(Path.join(checkout, ".env"))
  end

  test "a clone whose .env cannot be read says which file", %{project: project, task: task} do
    File.mkdir_p!(Path.join(project.clone_path, ".env"))
    source = Path.join(project.clone_path, ".env")

    assert {:error, ^source <> ": " <> _reason} = Git.copy_env_file(project, task)
  end

  describe "the sandbox's files" do
    setup %{project: project} do
      File.write!(Path.join(project.clone_path, ".env"), "FOO=bar\n")
      :ok
    end

    test "reads the sandbox's .env and exclude file and writes both back, merged", %{
      project: project,
      task: %{checkout_path: path} = task
    } do
      env = Path.join(path, ".env")
      exclude = Path.join(path, ".git/info/exclude")

      stub(Tools, :get_sandbox_file, fn
        ^task, ^env -> {:ok, "PORT=4100\nFOO=mine\n"}
        ^task, ^exclude -> {:ok, "# git ls-files\n"}
      end)

      expect(Tools, :put_sandbox_files, fn ^task, files ->
        assert [
                 %{path: ^env, data: written_env, mode: 0o644},
                 %{path: ^exclude, data: "# git ls-files\n/.env\n", mode: 0o644}
               ] = files

        assert written_env =~ "FOO=bar\n# <<< Rail: the project's .env <<<\nPORT=4100\n"
        :ok
      end)

      assert :ok = Git.copy_env_file(project, task)
    end

    test "writes a sandbox with no .env one, and leaves an exclude file that already ignores it", %{
      project: project,
      task: task
    } do
      stub(Tools, :get_sandbox_file, fn ^task, path ->
        if String.ends_with?(path, "exclude"), do: {:ok, "/.env\n"}, else: {:error, :missing}
      end)

      expect(Tools, :put_sandbox_files, fn ^task, [%{data: written_env}] ->
        assert written_env =~ "\nFOO=bar\n"
        :ok
      end)

      assert :ok = Git.copy_env_file(project, task)
    end

    test "says when the sandbox is not running, naming the checkout's .env", %{project: project, task: task} do
      stub(Tools, :get_sandbox_file, &call_original(Tools, :get_sandbox_file, [&1, &2]))

      path = Path.join(task.checkout_path, ".env")
      message = "#{path}: the task's sandbox is not running"
      assert {:error, ^message} = Git.copy_env_file(project, task)
    end

    test "says why a file could not be read or written, naming the checkout's .env", %{project: project, task: task} do
      path = Path.join(task.checkout_path, ".env")
      stub(Tools, :get_sandbox_file, fn _task, _path -> {:error, :timeout} end)
      assert {:error, "#{path}: :timeout"} == Git.copy_env_file(project, task)

      stub(Tools, :get_sandbox_file, fn _task, _path -> {:error, :missing} end)
      stub(Tools, :put_sandbox_files, fn _task, _files -> {:error, "no space left on device"} end)
      assert {:error, ~s(#{path}: "no space left on device")} == Git.copy_env_file(project, task)
    end
  end
end
