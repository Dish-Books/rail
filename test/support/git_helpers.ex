defmodule RailTest.GitHelpers do
  @moduledoc false

  alias Rail.Tools

  require Logger

  @git_timeout_ms 30_000

  @origin_glob "+refs/remotes/origin/*:refs/remotes/origin/*"

  @doc """
  Creates a real temporary git repository on disk with initial commits, at `:dir` when given, such as a project's
  `Rail.Projects.Schemas.Project.clone_path/1`. Registers an on_exit callback to clean up the directory when the test
  finishes.
  """
  def create_temp_git_repo(opts \\ []) do
    prefix = Keyword.get(opts, :prefix, "rail_git_test")
    branch = Keyword.get(opts, :branch, "main")
    initial_commit? = Keyword.get(opts, :initial_commit, true)

    dir =
      Keyword.get_lazy(opts, :dir, fn ->
        salt = Base.encode32(:crypto.strong_rand_bytes(5), case: :lower, padding: false)
        Path.join("/tmp", "#{prefix}_#{System.unique_integer([:positive])}_#{salt}")
      end)

    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    git!(dir, ["init", "-b", branch])
    git!(dir, ["config", "user.name", "Rail Test"])
    git!(dir, ["config", "user.email", "test@rail.local"])
    git!(dir, ["config", "commit.gpgsign", "false"])

    if initial_commit? do
      File.write!(Path.join(dir, "tracked.txt"), "one\n")
      git!(dir, ["add", "."])
      git!(dir, ["commit", "-m", "initial commit"])
    end

    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf(dir)
    end)

    dir
  end

  @doc """
  Lays a task out as Rail and its sandbox do: `origin` (`remote`), the project's clone of it (`clone`, at
  `Rail.Projects.Schemas.Project.clone_path/1`), and a task of a ticket in that project with its repository (`repo`),
  made by `Rail.Git.get_or_create_checkout/2`, and its checkout
  (`checkout`), cloned from the repository at the task's `checkout_path` as the sandbox's runner would. The runner's
  `sync` call is played here too (`Rail.Tools.call_sandbox/3`): it pushes the checkout's branch, its CI receipts and a
  snapshot of its uncommitted work into the repository; any other call goes on as it would. `:project` and `:task`
  take attributes for each. Needs the test's database.
  """
  def create_task_checkout(opts \\ []) do
    unique = System.unique_integer([:positive])
    scope = Rail.Scope.system_scope()
    remote = create_temp_git_repo(prefix: "rail_task_remote")
    git!(remote, ["config", "receive.denyCurrentBranch", "ignore"])

    attrs =
      Map.merge(
        %{
          name: "Task Checkout #{unique}",
          github_repo: "example/task-checkout-#{unique}",
          github_installation_id: 1,
          default_branch: "main",
          key: "TC#{unique}"
        },
        Map.new(Keyword.get(opts, :project, []))
      )

    {:ok, project} = Rail.Projects.create_project(scope, attrs)
    clone = Rail.Projects.Schemas.Project.clone_path(project)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(clone) end)
    File.mkdir_p!(Path.dirname(clone))
    git!(Path.dirname(clone), ["clone", "--quiet", remote, clone])

    {:ok, issue} =
      Rail.Issues.create_issue(scope, project, %{origin: :form, title: "Issue", description: "A task's checkout"})

    {:ok, task} = Rail.Pipeline.create_task(issue, :engineer)
    {:ok, task} = Rail.Pipeline.update_task(task, Map.new(Keyword.get(opts, :task, [])))
    ExUnit.Callbacks.on_exit(fn -> Enum.each([Path.dirname(task.checkout_path), task.scratch_path], &File.rm_rf/1) end)
    Req.Test.stub(Rail.GitHub.Client, &Req.Test.json(&1, %{"token" => "ghs_installation_token"}))
    {:ok, checkout} = Rail.Git.get_or_create_checkout(project, task)
    repo = Rail.Pipeline.Schemas.Task.repo_path(task)
    branch = task.branch_name || task.id
    File.mkdir_p!(checkout)
    git!(checkout, ["init", "--quiet"])
    git!(checkout, ["remote", "add", "origin", repo])
    git!(checkout, ["config", "remote.origin.fetch", @origin_glob])
    git!(checkout, ["fetch", "--quiet", "--no-tags", "origin", "refs/heads/#{branch}", @origin_glob])
    git!(checkout, ["checkout", "--quiet", "-B", branch, "FETCH_HEAD"])
    git!(checkout, ["config", "user.name", "Rail Test"])
    git!(checkout, ["config", "user.email", "test@rail.local"])
    git!(checkout, ["config", "commit.gpgsign", "false"])
    stub_runner_sync()

    %{
      remote: remote,
      clone: clone,
      project: project,
      issue: issue,
      task: task,
      repo: repo,
      checkout: checkout
    }
  end

  @doc """
  Plays the task's runner for `Tools.call_sandbox/3`: its `sync` pushes a checkout on this disk into the task's
  repository, as the runner would; anything else goes to the real call.
  """
  def stub_runner_sync, do: Mimic.stub(Tools, :call_sandbox, &runner_call/3)

  @doc """
  Executes a git command in the given directory and raises if it fails.
  """
  def git!(dir, args), do: git!(dir, args, 1)

  defp git!(dir, args, retries) do
    command = Task.async(fn -> Tools.run("git", args, cd: dir, stderr_to_stdout: true) end)

    case Task.yield(command, @git_timeout_ms) do
      {:ok, {out, 0}} ->
        out

      {:ok, {err, code}} ->
        raise "git #{Enum.join(args, " ")} in #{dir} failed (exit #{code}): #{err}"

      # coveralls-ignore-start (a git that never returns; CI has seen a plain init and commit do it,
      nil ->
        report = hung_report(command, dir, args)
        Task.shutdown(command, :brutal_kill)

        if retries > 0 do
          Logger.warning(report <> "Running it once more.")
          git!(dir, args, retries - 1)
        else
          raise report
        end

        # coveralls-ignore-stop
    end
  end

  # coveralls-ignore-start
  defp hung_report(command, dir, args) do
    ports =
      for port <- Port.list(), Port.info(port, :connected) == {:connected, command.pid}, do: Port.info(port, :os_pid)

    """
    git #{Enum.join(args, " ")} in #{dir} was still running after #{div(@git_timeout_ms, 1000)}s.
    The waiting process: #{inspect(Process.info(command.pid, [:status, :current_stacktrace, :messages]))}
    Its ports' OS processes: #{inspect(ports)}
    The newest processes on this machine:
    #{ps() |> String.split("\n", trim: true) |> Enum.take(-40) |> Enum.join("\n")}
    """
  end

  defp ps do
    {processes, _code} =
      System.cmd("ps", ["-eo", "pid,ppid,stat,etime,args", "--sort=start_time"], stderr_to_stdout: true, env: [])

    processes
  end

  # coveralls-ignore-stop

  defp runner_call(%Rail.Pipeline.Schemas.Task{} = task, "sync", %{"path" => path, "branch" => branch}) do
    if File.dir?(path) do
      index = Path.join(System.tmp_dir!(), "rail-test-wip-#{System.unique_integer([:positive])}.index")
      env = %{"GIT_INDEX_FILE" => index}

      try do
        with {:ok, head} <- run_git(path, ["rev-parse", "--verify", "HEAD"]),
             {:ok, _read} <- run_git(path, ["read-tree", "HEAD"], env),
             {:ok, _added} <- run_git(path, ["add", "-A"], env),
             {:ok, tree} <- run_git(path, ["write-tree"], env),
             {:ok, wip} <-
               run_git(path, [
                 "-c",
                 "user.name=Rail Test",
                 "-c",
                 "user.email=test@rail.local",
                 "commit-tree",
                 "--no-gpg-sign",
                 "-p",
                 "HEAD",
                 "-m",
                 "Rail: uncommitted work",
                 tree
               ]),
             {:ok, _pushed} <-
               run_git(path, [
                 "push",
                 "--quiet",
                 "--force",
                 "--no-verify",
                 Rail.Pipeline.Schemas.Task.repo_path(task),
                 "HEAD:refs/heads/#{branch}",
                 "refs/ci-receipts/*:refs/ci-receipts/*",
                 "#{wip}:refs/rail/wip"
               ]) do
          {:ok, %{"head" => head, "wip" => wip}}
        end
      after
        File.rm(index)
      end
    else
      {:error, :not_running}
    end
  end

  defp runner_call(task, method, params), do: Mimic.call_original(Tools, :call_sandbox, [task, method, params])

  defp run_git(path, args, env \\ %{}) do
    case Tools.run("git", args, cd: path, env: env, stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, _code} -> {:error, String.trim(output)}
    end
  end
end
