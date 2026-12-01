defmodule Rail.Tools.Actions.RunDevice do
  @moduledoc """
  Drives the iOS simulator or Android emulator on the Mac the agent's task is lent, with `priv/device`'s script for
  its platform, run there as the task's user over SSH from its pod: boot it and install and open an app, take a
  picture of its screen, or record it, which comes back to the pod's scratch folder. Each task's user has a device of
  its own, made the first time it is asked for.
  """

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @timeouts %{"connect" => to_timeout(minute: 6), "record-stop" => to_timeout(minute: 2)}
  @timeout_ms to_timeout(second: 30)
  @mac "ssh -F /tmp/rail-mac/config mac"

  @doc """
  Runs `action`, `connect`, `shot`, `record-start` or `record-stop`, on the device of `os_process`'s platform,
  which is iOS or Android. Takes `:app`, a built app to install and launch, `:link` to open on it, `:port`, the app
  server's port in the pod, which the device reaches on its own localhost, and `:file`, where a picture or a recording
  goes, on both sides. Returns `{:ok, output}`,
  `{:error, {:failed, output}}` when the script says it could not, or `{:error, reason}`.
  """
  def run_device(%OsProcess{platform: platform} = os_process, action, opts \\ []) when platform in [:ios, :android] do
    %OsProcess{task: %Task{} = task} = os_process = Repo.preload(os_process, :task)
    script = File.read!(Application.app_dir(:rail, "priv/device/#{platform}.sh"))

    env =
      %{
        "RAIL_DEVICE_STATE" => Path.join([task.scratch_path, ".rail", "device"]),
        "RAIL_DEVICE_APP" => opts[:app],
        "RAIL_DEVICE_LINK" => opts[:link],
        "RAIL_DEVICE_PORT" => opts[:port] && to_string(opts[:port])
      }
      |> Enum.reject(fn {_name, value} -> is_nil(value) end)
      |> Enum.map_join(" ", fn {name, value} -> "#{name}=#{quote_shell(value)}" end)

    remote = quote_shell("#{env} bash -s -- #{action} #{quote_shell(opts[:file] || "")}")

    command =
      forward(opts[:port]) <>
        "#{@mac} #{remote} <<'RAIL_DEVICE'\n#{script}\nRAIL_DEVICE\nstatus=$?\n" <>
        fetch_back(action, opts[:file]) <> "exit $status\n"

    case Tools.run_in_sandbox(os_process, command, timeout_ms: Map.get(@timeouts, action, @timeout_ms)) do
      {:ok, %{exit_code: 0, output: output}} -> {:ok, output}
      {:ok, %{output: output}} -> {:error, {:failed, output}}
      {:error, reason} -> {:error, reason}
    end
  end

  # The device dials the app's server on its own localhost, which the forward carries to the pod's.
  defp forward(nil), do: ""

  defp forward(port) do
    # One already up holds the port, so another fails at once and the first carries on.
    "#{@mac} -f -N -o ExitOnForwardFailure=yes -R #{port}:127.0.0.1:#{port} 2>/dev/null || true\n"
  end

  # A picture or recording made on the Mac comes to the same path in the pod, where Rail fetches it from.
  defp fetch_back(action, "/" <> _path = file) when action in ["shot", "record-stop"] do
    "if [ $status -eq 0 ]; then mkdir -p #{quote_shell(Path.dirname(file))} && " <>
      "scp -q -F /tmp/rail-mac/config mac:#{quote_shell(file)} #{quote_shell(file)} || status=1; fi\n"
  end

  defp fetch_back(_action, _file), do: ""

  defp quote_shell(value), do: "'" <> String.replace(value, "'", ~S('\'')) <> "'"
end
