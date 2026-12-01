defmodule Rail.Tools.Actions.BuildArgs do
  @moduledoc false

  @default_effort "high"

  @doc """
  Builds the command-line arguments list for a Claude Code run.

  Enforces exact flag order, read-only mode permissions, and resume flags per spec 03 §2.

  Options:
  - `:prompt`: string prompt
  - `:model`: model name string
  - `:reasoning_effort` or `:effort`: `"high" | "medium" | "low"` (default `"high"`)
  - `:read_only`: boolean (default `false`)
  - `:system_prompt`: string (included when non-empty) — appended to
    Claude Code's own system prompt rather than replacing it, which is what teaches
    the agent its tools (deferred MCP tools included)
  - `:conversation_id` or `:resume`: session id for resumption
  """
  def build_args(opts) when is_list(opts) do
    build_args(Map.new(opts))
  end

  def build_args(opts) when is_map(opts) do
    prompt = opts[:prompt] || ""
    model = opts[:model] || ""
    effort = opts[:reasoning_effort] || opts[:effort] || @default_effort
    read_only = Map.get(opts, :read_only, false)
    system_prompt = opts[:system_prompt]
    conversation_id = opts[:conversation_id] || opts[:resume]

    permission_flags =
      if read_only do
        ["--tools", ""]
      else
        ["--dangerously-skip-permissions"]
      end

    system_prompt_flags =
      if is_binary(system_prompt) and String.trim(system_prompt) != "" do
        ["--append-system-prompt", system_prompt]
      else
        []
      end

    resume_flags =
      if is_binary(conversation_id) and String.trim(conversation_id) != "" do
        ["--resume", conversation_id]
      else
        []
      end

    ["-p", prompt, "--model", model, "--effort", effort] ++
      permission_flags ++
      claude_mcp_flags() ++
      ["--output-format", "stream-json", "--verbose"] ++
      system_prompt_flags ++
      resume_flags
  end

  defp claude_mcp_flags do
    config = %{
      "mcpServers" => %{
        "rail" => %{
          "type" => "http",
          "url" => "${RAIL_MCP_URL}",
          "headers" => %{"Authorization" => "Bearer ${RAIL_MCP_TOKEN}"}
        }
      }
    }

    ["--mcp-config", Jason.encode!(config), "--strict-mcp-config", "--allowedTools", "mcp__rail"]
  end
end
