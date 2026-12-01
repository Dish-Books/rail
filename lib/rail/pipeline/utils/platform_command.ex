defmodule Rail.Pipeline.Utils.PlatformCommand do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Task

  @doc """
  `command` as it runs in the sandbox of the platform `settings` are for. The engineer's sandbox ran the worktree's
  setup already; any other runs its platform's setup script once first, marked done in its own scratch folder.
  """
  def platform_command(%Task{} = task, %{platform: platform, setup_script: script}, command) do
    if platform == Task.sandbox_platform(task) or script in [nil, ""] do
      command
    else
      marker = Path.join([task.scratch_path, ".rail", "setup-#{platform}"])

      """
      if [ ! -e '#{marker}' ]; then
        ./#{script} || exit $?
        mkdir -p '#{Path.dirname(marker)}' && touch '#{marker}'
      fi
      #{command}
      """
    end
  end
end
