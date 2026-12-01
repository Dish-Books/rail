defmodule Rail.Pipeline.Actions.RunPlatformCheck do
  @moduledoc """
  Runs a build or test command for one platform in the task's pod, against the engineer's checkout as it is, and waits
  for it: an iOS or Android one on a Mac lent to the task for it. An engineer builds the iOS app this way. The command
  is a process of the engineer's run that settles nothing of it.
  """

  import Rail.Pipeline.Utils.PlatformCommand

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Scope
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  # Time waiting for a Mac, beyond the platform's own CI timeout.
  @queue_ms to_timeout(minute: 15)
  @poll_ms 1_000

  @doc """
  Runs `command` for `platform` on `task` as a check of `os_process`'s run, the engineer's, and returns `{:ok,
  %{output:, exit_code:}}` once it exits, or `{:error, :timeout}` when it neither started nor finished in time, and
  was stopped.
  """
  def run_platform_check(%Task{} = task, %OsProcess{run_id: run_id}, platform, command)
      when platform in [:web, :ios, :android] and is_binary(command) do
    %Project{} = project = Repo.get!(Project, task.project_id)
    settings = Project.platform_settings(project, platform)
    run = Repo.get!(Run, run_id)
    # Rail's copy of the branch has the engineer's last commit, which the platform's sandbox checks out.
    _synced = Git.sync_checkout(task, fresh: true)
    timeout_ms = to_timeout(minute: settings.ci_timeout_minutes)

    opts = [
      platform: platform,
      head_sha: Git.branch_fingerprint(task)[:head_sha],
      timeout_ms: timeout_ms,
      reserved_cpus: settings.reserved_cpus,
      reserved_memory_gb: settings.reserved_memory_gb
    ]

    with {:ok, %OsProcess{id: id}} <-
           Tools.start_command_process(run, :check, platform_command(task, settings, command), opts) do
      wait(id, System.monotonic_time(:millisecond) + timeout_ms + @queue_ms)
    end
  end

  defp wait(id, deadline) do
    case Repo.get!(OsProcess, id) do
      %OsProcess{status: status, exit_code: code, run_id: run_id} when status in [:finished, :failed] ->
        output = %Run{id: run_id} |> Pipeline.list_run_events(os_process_id: id) |> Enum.map_join("\n", & &1.line)
        {:ok, %{output: output, exit_code: code}}

      %OsProcess{} = os_process ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@poll_ms)
          wait(id, deadline)
        else
          # coveralls-ignore-start (a check past its platform's CI timeout and a quarter hour in line)
          _stopped = Tools.stop_os_process(Scope.for_system(), os_process)
          {:error, :timeout}
          # coveralls-ignore-stop
        end
    end
  end
end
