defmodule Rail.Pipeline.Actions.EnsurePlatformSetup do
  @moduledoc """
  Runs a platform's setup script once in a sandbox other than the engineer's, before an agent there drives the app:
  the engineer's sandbox ran the worktree's setup already, and a QA or demo agent on another platform's needs its own.
  """

  import Rail.Pipeline.Utils.PlatformCommand
  import Rail.Pipeline.Utils.PlatformName

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @timeout_ms to_timeout(minute: 30)

  @doc """
  Sets up the sandbox `os_process` runs in for its platform, unless it needs nothing. Returns `:ok`, `{:refused,
  text}` when the script failed, or `{:error, reason}`.
  """
  def ensure_platform_setup(%Task{} = task, %OsProcess{platform: platform} = os_process) do
    settings = Project.platform_settings(Repo.get!(Project, task.project_id), platform)

    case platform_command(task, settings, "true") do
      "true" ->
        :ok

      command ->
        case Tools.run_in_sandbox(os_process, command, timeout_ms: @timeout_ms) do
          {:ok, %{exit_code: 0}} ->
            :ok

          {:ok, %{exit_code: code, output: output}} ->
            tail = output |> String.split("\n") |> Enum.take(-20) |> Enum.join("\n")
            {:refused, "#{platform_name(platform)}'s setup script exited with #{code}, so the app cannot run:\n#{tail}"}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end
end
