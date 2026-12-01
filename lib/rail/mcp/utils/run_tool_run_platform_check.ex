defmodule Rail.Mcp.Utils.RunToolRunPlatformCheck do
  @moduledoc """
  Runs a build or test command in another platform's sandbox for the engineer, against the commit its checkout is on,
  and answers with the end of the output and the exit status.
  """

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools

  @platforms %{"web" => :web, "ios" => :ios, "android" => :android}
  @tail_bytes 20_000

  @doc ~s(Runs `arguments["command"]` in the sandbox of `arguments["platform"]` on `task`.)
  def run_tool_run_platform_check(%Task{} = task, %{"platform" => platform, "command" => "" <> command}, opts)
      when is_map_key(@platforms, platform) do
    case Pipeline.run_platform_check(task, Keyword.fetch!(opts, :os_process), @platforms[platform], command) do
      {:ok, %{output: output, exit_code: code}} ->
        text = Tools.plain_text(output)
        cut = if byte_size(text) > @tail_bytes, do: "(the start is cut)\n", else: ""
        {:ok, "Exit status: #{code}\n\n#{cut}#{String.slice(text, -@tail_bytes..-1//1)}"}

      {:error, :timeout} ->
        {:refused, "The #{platform} check neither started nor finished in time, so it was stopped. Try again later."}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def run_tool_run_platform_check(%Task{}, _arguments, _opts) do
    {:refused, "run_platform_check needs `platform`, one of web, ios or android, and a `command` to run. Nothing ran."}
  end
end
