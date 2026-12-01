defmodule Rail.Tools.Actions.RunDevice do
  @moduledoc """
  Drives the iOS simulator or Android emulator of the sandbox an agent's process runs in, with `priv/device`'s
  script for its platform, as that sandbox's user: boot it and install and open an app, take a picture of its screen,
  or record it. Each sandbox user has a device of its own, made the first time it is asked for.
  """

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @timeouts %{"connect" => to_timeout(minute: 6), "record-stop" => to_timeout(minute: 2)}
  @timeout_ms to_timeout(second: 30)

  @doc """
  Runs `action`, `connect`, `shot`, `record-start` or `record-stop`, on the device of `os_process`'s platform,
  which is iOS or Android. Takes `:app`, a built app to install and launch, `:link` to open on it, `:port`, the app
  server's port on the sandbox's loopback, and `:file`, where a picture or a recording goes. Returns `{:ok, output}`,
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

    command = "#{env} bash -s -- #{action} #{quote_shell(opts[:file] || "")} <<'RAIL_DEVICE'\n#{script}\nRAIL_DEVICE\n"

    case Tools.run_in_sandbox(os_process, command, timeout_ms: Map.get(@timeouts, action, @timeout_ms)) do
      {:ok, %{exit_code: 0, output: output}} -> {:ok, output}
      {:ok, %{output: output}} -> {:error, {:failed, output}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp quote_shell(value), do: "'" <> String.replace(value, "'", ~S('\'')) <> "'"
end
