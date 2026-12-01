defmodule Rail.Mcp.Utils.RunToolMacConnect do
  @moduledoc """
  Lends the calling agent's task a Mac for iOS or Android: the task's own macOS user there, reached from the agent's
  pod with `ssh -F /tmp/rail-mac/config mac`, which Rail tunnels to the Mac's sshd. The Mac lends itself to one task at
  a time, so a call waits while another task holds it. The grant ends with the agent's turn, or `mac_release`.
  """

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @ssh "ssh -F /tmp/rail-mac/config mac"
  @wait_ms to_timeout(minute: 10)
  @poll_ms 5_000

  @doc """
  Lends `task` a Mac for `arguments["platform"]`, `ios` or `android` (the agent's own platform when it has one), and
  puts the key and config in the agent's pod. Takes `:wait_ms`, how long to wait for a Mac another task holds, and
  `:poll_ms`, how often to ask again meanwhile.
  """
  def run_tool_mac_connect(%Task{} = task, arguments, opts) do
    os_process = Keyword.fetch!(opts, :os_process)

    with {:ok, platform} <- platform(arguments, os_process),
         {:ok, files} <-
           lend(os_process, platform, deadline(opts), Keyword.get(opts, :poll_ms, @poll_ms)),
         :ok <- Tools.put_sandbox_files(task, files),
         :ok <- profile(os_process, task, platform) do
      {:ok,
       """
       The Mac is yours until your turn ends or you call mac_release. Reach it from your pod as your task's own macOS user:
       - `#{@ssh} '<command>'` runs a command there, `xcodebuild`, `xcrun simctl`, `adb`, `maestro test` and the like.
       - `rsync -a --delete --filter=':- .gitignore' -e '#{@ssh}' ./ mac:#{task.checkout_path}/` copies your checkout there first, leaving what git ignores, so the Mac keeps its own builds: build from that path.
       - `#{@ssh} -f -N -R <port>:127.0.0.1:<port>` lets the simulator or emulator reach your app's server in your pod on its own localhost.
       """}
    end
  end

  defp platform(%{"platform" => platform}, _os_process) when platform in ["ios", "android"],
    do: {:ok, String.to_existing_atom(platform)}

  defp platform(%{}, %OsProcess{platform: platform}) when platform in [:ios, :android], do: {:ok, platform}
  defp platform(%{}, %OsProcess{}), do: {:refused, "Say which `platform` you need the Mac for: `ios` or `android`."}

  defp deadline(opts), do: System.monotonic_time(:millisecond) + Keyword.get(opts, :wait_ms, @wait_ms)

  defp lend(os_process, platform, deadline, poll_ms) do
    case Tools.grant_mac(os_process, platform: platform) do
      {:ok, _grant, files} ->
        {:ok, files}

      {:error, :busy} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(poll_ms)
          lend(os_process, platform, deadline, poll_ms)
        else
          {:refused, "Every Mac with that simulator is lent to another task. Try again later."}
        end

      {:error, reason} ->
        {:refused, "No Mac could be lent: #{reason}"}
    end
  end

  # The platform's environment, such as DEVELOPER_DIR or ANDROID_HOME, in every shell of the task's user on the Mac.
  defp profile(%OsProcess{} = os_process, %Task{} = task, platform) do
    %Project{} = project = Repo.get!(Project, task.project_id)

    exports =
      Enum.map_join(Project.platform_settings(project, platform).env, "", fn {k, v} ->
        "export #{k}=#{quote_shell(v)}\n"
      end)

    command = "#{@ssh} 'cat > ~/.rail-env' <<'RAIL_ENV'\n#{exports}RAIL_ENV\n"

    case Tools.run_in_sandbox(os_process, command) do
      {:ok, %{exit_code: 0}} ->
        :ok

      {:ok, %{output: output}} ->
        {:refused, "The Mac was lent, but could not be reached over SSH: #{String.trim(output)}"}

      {:error, reason} ->
        {:refused, "The Mac was lent, but could not be reached over SSH: #{inspect(reason)}"}
    end
  end

  defp quote_shell(value), do: "'" <> String.replace(value, "'", ~S('\'')) <> "'"
end
