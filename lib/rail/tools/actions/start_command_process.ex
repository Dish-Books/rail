defmodule Rail.Tools.Actions.StartCommandProcess do
  @moduledoc false

  import Rail.Tools.Utils.EnqueueSandbox

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools.Schemas.OsProcess

  @exit_var "__RAIL_EXIT_PATH"
  @default_timeout_ms to_timeout(minute: 30)
  @mac "ssh -F /tmp/rail-mac/config mac"

  @doc """
  Runs `command` through `/bin/sh` in `run`'s checkout as an OS process of `kind`,
  followed like an agent's and settled by `run_finished/3` when it exits. A command for iOS or Android runs on the Mac
  the task is lent for it: the checkout is copied to the task's user there first, and the command runs in that copy,
  with the platform's environment.

  Takes `:timeout_ms`, after which it is stopped, counted from when it starts
  rather than from when it joined the line, `:env`, `:head_sha`, the commit it is
  being run against, `:reserved_cpus`, which defaults to what the run's role
  reserves, as setup holds, `:reserved_memory_gb`, and `:platform`, the engineer's by default. Returns `{:ok, os_process}` with `:run` and
  `:task` loaded, running or waiting, or `{:error, reason}`.
  """
  def start_command_process(%Run{} = run, kind, command, opts \\ []) when is_binary(command) do
    %Run{task: %Task{} = task, role: %Role{} = role} = run = Repo.preload(run, [:role, task: :project])
    os_process = insert_os_process(run, kind, command, opts)

    env = opts |> Keyword.get(:env, %{}) |> Map.put(@exit_var, OsProcess.exit_path(os_process))

    spec = %{
      "executable" => "/bin/sh",
      "args" => ["-c", script(on_mac(command, os_process, task))],
      "env" => env,
      "cwd" => task.checkout_path,
      "stdout_path" => os_process.stream_path,
      "stderr_path" => os_process.stream_path,
      "timeout_ms" => Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    }

    requests = %{
      cpus: Keyword.get(opts, :reserved_cpus, role.reserved_cpus),
      memory_gb: Keyword.get(opts, :reserved_memory_gb) || role.reserved_memory_gb
    }

    case enqueue_sandbox(os_process, run, spec, requests) do
      {:ok, os_process} -> {:ok, %{os_process | run: run, task: task}}
      {:waiting, os_process} -> {:ok, %{os_process | run: %{run | status: :waiting_for_resources}, task: task}}
      {:error, reason} -> {:error, reason}
    end
  end

  # The status goes to a file as well as the port, because the port dies with the
  # BEAM and a command outlives it. A subshell, so a command that exits still gets it written.
  defp script(command) do
    "(\n#{command}\n)\nstatus=$?\necho $status > \"$#{@exit_var}\"\nexit $status\n"
  end

  # The pod has the checkout; the Mac has Xcode and the simulators. The copy leaves what git ignores on both sides,
  # so the Mac keeps what it built before and gets none of the pod's Linux builds.
  defp on_mac(command, %OsProcess{platform: platform}, %Task{project: %Project{} = project} = task)
       when platform in [:ios, :android] do
    exports =
      Enum.map_join(Project.platform_settings(project, platform).env, "", fn {key, value} ->
        "export #{key}=#{quote_shell(value)}\n"
      end)

    """
    rsync -a --delete --filter=':- .gitignore' -e '#{@mac}' ./ mac:#{quote_shell(task.checkout_path <> "/")} || exit $?
    #{@mac} 'sh -s' <<'RAIL_MAC'
    #{exports}cd #{quote_shell(task.checkout_path)} || exit 1
    #{command}
    RAIL_MAC
    """
  end

  defp on_mac(command, %OsProcess{}, %Task{}), do: command

  defp quote_shell(value), do: "'" <> String.replace(value, "'", ~S('\'')) <> "'"

  defp insert_os_process(%Run{} = run, kind, command, opts) do
    id = UXID.generate!(prefix: "proc")
    stream_path = Path.join([run.task.scratch_path, "streams", "#{id}.log"])
    stream_path |> Path.dirname() |> File.mkdir_p!()
    File.write!(stream_path, "")

    %OsProcess{id: id}
    |> OsProcess.changeset(%{
      run_id: run.id,
      task_id: run.task_id,
      platform: Keyword.get(opts, :platform, Task.sandbox_platform(run.task)),
      reserved_memory_gb: Keyword.get(opts, :reserved_memory_gb),
      kind: kind,
      command: command,
      stream_path: stream_path,
      status: :starting,
      started_at: DateTime.utc_now(),
      head_sha: Keyword.get(opts, :head_sha)
    })
    |> Repo.insert!()
  end
end
