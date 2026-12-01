defmodule Rail.Mcp.Utils.RunToolDeviceConnect do
  @moduledoc """
  The device version of `browser_connect`, for QA and the demo on iOS or Android: borrows the Mac for the task, as
  `mac_connect` does, then boots the task's own simulator or emulator there, installs and opens the app the agent
  built, and signs it in with the account seed's test sign-in link.
  The agent then drives it with Maestro, and `qa_shot`, `save_screen` and the demo tools take their pictures and
  recording from it.
  """

  import Rail.Mcp.Utils.AccountSeed
  import Rail.Mcp.Utils.RunToolMacConnect

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @doc "Boots the device of the calling agent's platform on `task` and opens `arguments[\"app\"]` on it."
  def run_tool_device_connect(%Task{} = task, arguments, opts) do
    os_process = Keyword.fetch!(opts, :os_process)

    with :ok <- device(os_process),
         {:ok, app} <- app(arguments),
         {:ok, _lent} <- run_tool_mac_connect(task, %{}, opts),
         :ok <- Pipeline.ensure_platform_setup(task, os_process),
         {:ok, seeded} <- seed(task, os_process, app),
         {:ok, output} <- Tools.run_device(os_process, "connect", app: app, link: seeded[:link], port: port(seeded)) do
      {:ok,
       """
       #{String.trim(output)}
       #{signed_in(task, seeded)}
       Drive it with Maestro: write each flow as YAML under #{task.scratch_path} and run `maestro test <flow>.yaml`, which taps, types and asserts on what the screen shows. `qa_shot` and `save_screen` take their pictures from this device, and the demo tools record it. Call device_connect again with a new build to install it; the device keeps its state between calls.
       """}
    else
      {:error, {:failed, output}} -> {:refused, "The device could not be readied. Its script said:\n#{tail(output)}"}
      refused_or_error -> refused_or_error
    end
  end

  defp device(%OsProcess{platform: platform}) when platform in [:ios, :android], do: :ok

  defp device(%OsProcess{}),
    do: {:refused, "device_connect is for QA and the demo on iOS or Android; on web, use browser_connect."}

  defp app(%{"app" => "/" <> _path = app}), do: {:ok, app}
  defp app(%{"app" => _other}), do: {:refused, "`app` is the absolute path of the app you built. Nothing was opened."}
  defp app(%{}), do: {:ok, nil}

  # The seed signs the app in only with an app to open the link in, and once a session has one.
  defp seed(%Task{project: %Project{account_seed_command: seed}}, os_process, "" <> _app) when seed not in [nil, ""],
    do: account_seed(seed, os_process)

  defp seed(%Task{}, _os_process, _app), do: {:ok, %{}}

  defp port(%{link: link}), do: URI.parse(link).port
  defp port(%{}), do: nil

  defp signed_in(%Task{}, %{email: "" <> email}), do: "Signed in as: #{email}, an account of this device's own."

  defp signed_in(%Task{project: %Project{account_seed_command: seed}}, %{}) when seed in [nil, ""],
    do: "Account seed: none, so sign in as your prompt says."

  defp signed_in(%Task{}, _seeded), do: ""

  defp tail(output), do: output |> String.split("\n") |> Enum.take(-20) |> Enum.join("\n")
end
