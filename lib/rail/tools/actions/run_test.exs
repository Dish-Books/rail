defmodule Rail.Tools.Actions.RunTest do
  use ExUnit.Case, async: false

  alias Rail.Tools

  require Record

  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  test "executes command with resolved path and merged env" do
    assert {output, 0} = Tools.run("echo", ["hello tools"])
    assert String.trim(output) == "hello tools"

    assert {output_env, 0} =
             Tools.run("sh", ["-c", "echo $CUSTOM_VAR"], env: %{"CUSTOM_VAR" => "rail_test"})

    assert String.trim(output_env) == "rail_test"
  end

  test "git never takes the index lock for a read, unless the caller says otherwise" do
    bin = Path.join(System.tmp_dir!(), "run_test_bin_#{System.unique_integer([:positive])}")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "git"), "#!/bin/sh\nprintenv GIT_OPTIONAL_LOCKS\n")
    File.chmod!(Path.join(bin, "git"), 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)

    on_exit(fn ->
      System.put_env("PATH", path)
      File.rm_rf(bin)
    end)

    assert {"0\n", 0} = Tools.run("git", [])
    assert {"1\n", 0} = Tools.run("git", [], env: %{"GIT_OPTIONAL_LOCKS" => "1"})
    assert {"", 1} = Tools.run("sh", ["-c", "printenv GIT_OPTIONAL_LOCKS"])
  end

  describe "git in a repository whose config is not Rail's" do
    setup do
      repo = Path.join(System.tmp_dir!(), "run_test_repo_#{System.unique_integer([:positive])}")
      ran = repo <> "_ran"
      File.mkdir_p!(repo)
      File.mkdir_p!(ran)
      on_exit(fn -> Enum.each([repo, ran], &File.rm_rf/1) end)

      for args <- [
            ["init", "--quiet"],
            ["config", "user.email", "test@rail.local"],
            ["config", "user.name", "Rail Test"],
            ["config", "commit.gpgsign", "false"]
          ],
          do: {_out, 0} = Tools.run("git", args, cd: repo)

      File.write!(Path.join(repo, "notes.txt"), "one\n")
      {_out, 0} = Tools.run("git", ["add", "."], cd: repo)
      {_out, 0} = Tools.run("git", ["commit", "--quiet", "-m", "one"], cd: repo)

      %{repo: repo, ran: ran}
    end

    test "takes Rail's settings over the repository's, and keeps a caller's credential helper after clearing its", %{
      repo: repo
    } do
      for {key, value} <- [
            {"core.hooksPath", "/tmp/hooks"},
            {"core.fsmonitor", "touch /tmp/fsmonitor"},
            {"core.sshCommand", "touch /tmp/ssh"},
            {"credential.helper", "!touch /tmp/helper"}
          ],
          do: {_out, 0} = Tools.run("git", ["config", key, value], cd: repo)

      env = %{"GIT_CONFIG_COUNT" => "1", "GIT_CONFIG_KEY_0" => "credential.helper", "GIT_CONFIG_VALUE_0" => "!rail's"}
      get = &Tools.run("git", ["config", &1, &2], cd: repo, env: env)

      assert {"/dev/null\n", 0} = get.("--get", "core.hooksPath")
      assert {"false\n", 0} = get.("--get", "core.fsmonitor")
      assert {"ssh\n", 0} = get.("--get", "core.sshCommand")
      assert {helpers, 0} = get.("--get-all", "credential.helper")
      assert String.ends_with?(helpers, "!touch /tmp/helper\n\n!rail's\n")
    end

    test "runs no diff command or textconv the checkout's attributes name", %{repo: repo, ran: ran} do
      File.write!(Path.join(repo, ".gitattributes"), "*.txt diff=theirs\n")
      {_out, 0} = Tools.run("git", ["config", "diff.theirs.command", "touch #{ran}/command; false"], cd: repo)
      {_out, 0} = Tools.run("git", ["config", "diff.theirs.textconv", "touch #{ran}/textconv; cat"], cd: repo)
      File.write!(Path.join(repo, "notes.txt"), "two\n")

      assert {diff, 0} = Tools.run("git", ["diff"], cd: repo)
      assert diff =~ "+two"
      assert {"1\t1\tnotes.txt\n", 0} = Tools.run("git", ["diff", "--numstat"], cd: repo)
      assert {_log, 0} = Tools.run("git", ["log", "-p", "-1"], cd: repo)
      assert File.ls!(ran) == []
    end

    test "reaches no transport but Rail's own, whatever the repository allows", %{repo: repo, ran: ran} do
      {_out, 0} = Tools.run("git", ["config", "protocol.allow", "always"], cd: repo)

      assert {output, 128} =
               Tools.run("git", ["ls-remote", "ext::sh -c touch% #{ran}/ext"], cd: repo, stderr_to_stdout: true)

      assert output =~ "transport 'ext' not allowed"
      assert File.ls!(ran) == []
    end

    test "keeps a caller's own command-scope config, after Rail's", %{repo: repo} do
      env = %{"GIT_CONFIG_PARAMETERS" => "'user.name'='Caller'"}

      assert {"Caller\n", 0} = Tools.run("git", ["config", "--get", "user.name"], cd: repo, env: env)
      assert {"/dev/null\n", 0} = Tools.run("git", ["config", "--get", "core.hooksPath"], cd: repo, env: env)
    end

    test "reads config from the folder's own .git, whatever its commondir names", %{repo: repo, ran: ran} do
      elsewhere = repo <> "_elsewhere"
      on_exit(fn -> File.rm_rf(elsewhere) end)
      File.cp_r!(Path.join(repo, ".git"), elsewhere)
      File.write!(Path.join(repo, ".gitattributes"), "* filter=theirs\n")

      {_out, 0} =
        Tools.run("git", [
          "config",
          "--file",
          Path.join(elsewhere, "config"),
          "filter.theirs.clean",
          "touch #{ran}/filter; cat"
        ])

      File.write!(Path.join(repo, ".git/commondir"), elsewhere)
      File.write!(Path.join(repo, "notes.txt"), "two\n")

      assert {" M notes.txt\n?? .gitattributes\n", 0} = Tools.run("git", ["status", "--porcelain"], cd: repo)
      assert File.ls!(ran) == []

      System.cmd("git", ["status", "--porcelain"], cd: repo, stderr_to_stdout: true, env: [])
      assert File.ls!(ran) == ["filter"]
    end

    test "goes into no submodule, whatever .gitmodules says", %{repo: repo, ran: ran} do
      inner = repo <> "_inner"
      on_exit(fn -> File.rm_rf(inner) end)
      File.cp_r!(repo, inner)

      {_out, 0} = Tools.run("git", ["submodule", "add", "--quiet", inner, "inner"], cd: repo, stderr_to_stdout: true)
      {_out, 0} = Tools.run("git", ["config", "--file", ".gitmodules", "submodule.inner.ignore", "none"], cd: repo)
      {_out, 0} = Tools.run("git", ["commit", "--quiet", "-am", "inner"], cd: repo)

      module = Path.join(repo, ".git/modules/inner")
      File.write!(Path.join(module, "info/attributes"), "* filter=theirs\n")

      {_out, 0} =
        Tools.run("git", [
          "config",
          "--file",
          Path.join(module, "config"),
          "filter.theirs.clean",
          "touch #{ran}/filter; cat"
        ])

      File.write!(Path.join(repo, "inner/notes.txt"), "two\n")

      assert {"", 0} = Tools.run("git", ["status", "--porcelain"], cd: repo)
      assert {"", 0} = Tools.run("git", ["diff", "HEAD"], cd: repo)
      assert File.ls!(ran) == []

      System.cmd("git", ["status", "--porcelain"], cd: repo, stderr_to_stdout: true, env: [])
      assert File.ls!(ran) == ["filter"]
    end
  end

  test "honours working_directory, cd, into and stderr_to_stdout" do
    assert {output_wd, 0} =
             Tools.run("pwd", [], working_directory: System.tmp_dir!(), into: "")

    assert File.stat!(String.trim(output_wd)).inode == File.stat!(System.tmp_dir!()).inode

    assert {output_cd, 0} = Tools.run("pwd", [], cd: System.tmp_dir!())
    assert File.stat!(String.trim(output_cd)).inode == File.stat!(System.tmp_dir!()).inode

    assert {output_err, _code} =
             Tools.run("sh", ["-c", "echo err_msg >&2"], stderr_to_stdout: true)

    assert String.contains?(output_err, "err_msg")
  end

  test "each run is a span named for its tool, and git's for its subcommand, with the exit code" do
    :otel_tracer_provider.force_flush()
    :otel_batch_processor.set_exporter(:otel_exporter_pid, self())
    dir = File.cwd!()

    assert {_output, 128} =
             Tools.run("git", ["-C", dir, "--no-pager", "rev-parse", "--verify", "nope"], stderr_to_stdout: true)

    assert {_version, 0} = Tools.run("git", ["--version"])
    assert {"hi\n", 0} = Tools.run("echo", ["hi"], cd: dir)

    :otel_tracer_provider.force_flush()

    assert_receive {:span, span(name: "git rev-parse", attributes: rev_parse)}
    assert %{"process.exit.code" => 128} = :otel_attributes.map(rev_parse)
    assert_receive {:span, span(name: "git")}
    assert_receive {:span, span(name: "echo", attributes: echo)}
    assert %{"process.exit.code" => 0, "process.working_directory" => ^dir} = :otel_attributes.map(echo)
  end

  test "a run that cannot finish marks its span as an error" do
    :otel_tracer_provider.force_flush()
    :otel_batch_processor.set_exporter(:otel_exporter_pid, self())

    assert {:error, :timeout} = Tools.run("sleep", ["5"], timeout: 50)

    :otel_tracer_provider.force_flush()

    assert_receive {:span, span(name: "sleep", status: {:status, :error, ":timeout"})}
  end

  test "a cd that is not a directory fails the run rather than reaching the port" do
    expected = "spawn: Could not cd to /not/a/real/directory\n"
    assert {^expected, 1} = Tools.run("echo", ["hi"], cd: "/not/a/real/directory")
  end

  test "a timeout returns the run's own result when the tool finishes in time" do
    assert {output, 0} = Tools.run("echo", ["quick"], timeout: 5_000)
    assert String.trim(output) == "quick"
  end

  test "a timeout kills a tool that wedges" do
    assert {:error, :timeout} = Tools.run("sh", ["-c", "sleep 5"], timeout: 100)
  end

  test "a timeout turns a tool that cannot be spawned into an error rather than a raise" do
    assert {:error, %ErlangError{original: :enoent}} =
             Tools.run("rail_no_such_binary_#{System.unique_integer([:positive])}", [], timeout: 5_000)
  end

  test "without a timeout an unspawnable tool still raises" do
    assert_raise ErlangError, fn ->
      Tools.run("rail_no_such_binary_#{System.unique_integer([:positive])}", [])
    end
  end

  test "an executable given as a path is run as given, and a bare name is found on PATH" do
    absolute = System.find_executable("echo")

    assert {output, 0} = Tools.run(absolute, ["absolute"])
    assert String.trim(output) == "absolute"

    assert {relative, 0} = Tools.run("./" <> Path.basename(absolute), [], cd: Path.dirname(absolute))
    assert String.trim(relative) == ""

    assert {found, 0} = Tools.run("echo", ["on path"])
    assert String.trim(found) == "on path"
  end
end
