defmodule Rail.Tools.Actions.StartCommandProcess do
  @moduledoc false

  import Rail.Tools.Utils.EnqueueSandbox

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools.Schemas.OsProcess

  @default_timeout_ms to_timeout(minute: 30)

  @doc """
  Runs `command` through `/bin/sh` in `run`'s checkout as an OS process of `kind`,
  followed like an agent's and settled by `run_finished/3` when it exits. A command for iOS or Android runs on the Mac
  the task is lent for it: the checkout is copied to the task's user there first, and the command runs in that copy,
  with the platform's environment.

  Takes `:timeout_ms`, after which it is stopped, counted from when it starts
  rather than from when it joined the line, `:env`, `:head_sha`, the commit it is
  being run against, `:reserved_cpus` and `:reserved_memory_gb`, which default to what the run's role reserves,
  and `:platform`, the engineer's by default. Returns `{:ok, os_process}` with `:run` and
  `:task` loaded, running or waiting, or `{:error, reason}`.
  """
  def start_command_process(%Run{} = run, kind, command, opts \\ []) when is_binary(command) do
    %Run{task: %Task{} = task, role: %Role{} = role} = run = Repo.preload(run, [:role, task: :project])
    os_process = insert_os_process(run, kind, command, opts)

    spec = %{
      "executable" => "/bin/sh",
      "args" => ["-c", on_mac(command, os_process, task)],
      "env" => Keyword.get(opts, :env, %{}),
      "cwd" => task.checkout_path,
      "stdout_path" => os_process.stream_path,
      "stderr_path" => os_process.stream_path,
      "timeout_ms" => Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    }

    requests = %{
      cpus: Keyword.get(opts, :reserved_cpus) || role.reserved_cpus,
      memory_gb: Keyword.get(opts, :reserved_memory_gb) || role.reserved_memory_gb
    }

    case enqueue_sandbox(os_process, run, spec, requests) do
      {:ok, os_process} -> {:ok, %{os_process | run: run, task: task}}
      {:waiting, os_process} -> {:ok, %{os_process | run: %{run | status: :waiting_for_resources}, task: task}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp on_mac(command, %OsProcess{platform: platform} = os_process, %Task{project: %Project{} = project} = task)
       when platform in [:ios, :android] do
    ssh = "ssh -F #{OsProcess.mac_dir(os_process)}/config"

    exports =
      Enum.map_join(Project.platform_settings(project, platform).env, "", fn {key, value} ->
        "export #{key}=#{quote_shell(value)}\n"
      end)

    """
    rsync -a --delete --filter=':- .gitignore' -e '#{ssh}' ./ mac:#{quote_shell(task.checkout_path <> "/")} || exit $?
    #{ssh} mac 'sh -s' <<'RAIL_MAC'
    #{exports}cd #{quote_shell(task.checkout_path)} || exit 1
    #{command}
    RAIL_MAC
    """
  end

  defp on_mac(command, %OsProcess{}, %Task{}), do: command

  defp quote_shell(value), do: "'" <> String.replace(value, "'", ~S('\'')) <> "'"

  defp insert_os_process(%Run{} = run, kind, command, opts) do
    id = UXID.generate!(prefix: "proc")

    %OsProcess{id: id}
    |> OsProcess.changeset(%{
      run_id: run.id,
      task_id: run.task_id,
      platform: Keyword.get(opts, :platform, Task.sandbox_platform(run.task)),
      reserved_memory_gb: Keyword.get(opts, :reserved_memory_gb),
      kind: kind,
      command: command,
      stream_path: Path.join([run.task.scratch_path, "streams", "#{id}.log"]),
      status: :starting,
      started_at: DateTime.utc_now(),
      head_sha: Keyword.get(opts, :head_sha)
    })
    |> Repo.insert!()
  end
end
