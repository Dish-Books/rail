defmodule Rail.Tools.ClaudeEvents do
  @moduledoc """
  Parses NDJSON event streams emitted by the Claude CLI (`claude --output-format stream-json`).

  Handles system initialization, agent prose and tool use, tool errors, rate limits,
  and final execution results with cumulative usage accounting.

  A subagent call is `[subagent <call>] <type> · <description>` and its result `[subagent end <call>]`;
  each line from inside it is the line it would be anywhere else, behind `[within <call>]`.

  `ended_subagents` holds the `{type, description}` of each subagent whose call has answered, newest first,
  for whoever follows the stream to take and clear. One sent to the background answers as it starts, not as
  it finishes, so it is never among them.
  """

  alias Rail.Pipeline.Schemas.Run
  alias Rail.Tools.ToolSummarizer

  @subagent_tools ["Task", "Agent"]

  defstruct [
    :conversation_id,
    :result_error,
    :rate_limit,
    :usage_limit,
    logs: [],
    final_text: "",
    assistant_text: "",
    usage: %Run.Usage{},
    base_usage: %Run.Usage{},
    message_usage: %{},
    streamed_usage: %Run.Usage{},
    tool_names: %{},
    subagent_calls: %{},
    ended_subagents: [],
    num_turns: 0,
    thinking_tokens: 0,
    saw_result: false,
    authentication_failed: false
  ]

  @doc """
  Initializes a new Claude event parser state struct.
  """
  def new(opts \\ [])

  def new(opts) when is_list(opts) do
    new(Map.new(opts))
  end

  def new(opts) when is_map(opts) do
    %__MODULE__{
      conversation_id: opts[:conversation_id],
      usage: opts[:usage] || %Run.Usage{},
      base_usage: opts[:usage] || %Run.Usage{},
      num_turns: opts[:num_turns] || 0,
      thinking_tokens: opts[:thinking_tokens] || 0
    }
  end

  @doc """
  Parses a raw NDJSON line from the Claude stdout stream.

  Non-JSON stdout (like banners or warnings) is captured as a raw log line.
  Empty or whitespace-only lines are ignored.
  """
  def parse_line(%__MODULE__{} = state, line) when is_binary(line) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" ->
        state

      String.starts_with?(trimmed, "{") ->
        case Jason.decode(line) do
          {:ok, %{} = event} ->
            handle_event(state, event)

          {:error, _decode_error} ->
            append_log(state, line)
        end

      true ->
        append_log(state, line)
    end
  end

  @doc """
  Dispatches a decoded JSON event map to the appropriate handler based on its `"type"`.
  """
  def handle_event(%__MODULE__{} = state, %{"type" => "system"} = event) do
    state = maybe_update_conversation_id(state, event["session_id"])

    if event["subtype"] == "init" do
      tools_count = count_list(event["tools"])
      servers_count = count_list(event["mcp_servers"])
      id_display = state.conversation_id || "?"
      log_line = "[init] session #{id_display} · #{tools_count} tools · #{servers_count} MCP servers"

      append_log(state, log_line)
    else
      state
    end
  end

  def handle_event(%__MODULE__{} = state, %{"type" => "assistant"} = event) do
    content = get_in(event, ["message", "content"])
    state = stream_usage(state, event["message"])
    within = within(event)

    if is_list(content) do
      Enum.reduce(content, state, &process_assistant_block(&1, &2, within))
    else
      state
    end
  end

  def handle_event(%__MODULE__{} = state, %{"type" => "user"} = event) do
    content = get_in(event, ["message", "content"])
    within = within(event)

    if is_list(content) do
      Enum.reduce(content, state, &process_user_block(&1, &2, within))
    else
      state
    end
  end

  def handle_event(%__MODULE__{} = state, %{"type" => "rate_limit_event"} = event) do
    info = event["rate_limit_info"]

    cond do
      is_map(info) and info["status"] == "rejected" ->
        resets_at = info["resetsAt"] || info["resets_at"]
        append_log(%{state | rate_limit: limit(info)}, "[rate limit] #{info["status"]} until #{resets_at}")

      is_map(info) and info["status"] != "allowed" ->
        resets_at = info["resetsAt"] || info["resets_at"]
        append_log(state, "[rate limit] #{info["status"]} until #{resets_at}")

      true ->
        state
    end
  end

  def handle_event(%__MODULE__{} = state, %{"type" => "result"} = event) do
    state = maybe_update_conversation_id(state, event["session_id"])
    final_text = event["result"] || ""
    usage = extract_usage(event, state.usage)
    thinking_tokens = extract_thinking_tokens(event, state.thinking_tokens)
    num_turns = to_int(event["num_turns"])
    subtype = event["subtype"]

    prompt_too_long? = event["terminal_reason"] == "prompt_too_long"

    is_error =
      prompt_too_long? or event["is_error"] == true or (is_binary(subtype) and subtype != "success")

    detail = if final_text == "", do: "", else: ": #{ToolSummarizer.truncate(final_text, 300)}"

    result_error =
      cond do
        prompt_too_long? -> "the prompt was too long for the model" <> detail
        is_error -> "claude reported #{subtype}" <> detail
        true -> state.result_error
      end

    result_log = Enum.join(["[result] #{subtype}" | List.wrap(Run.usage(usage))], " · ")

    error_logs = if is_error, do: ["[error] #{result_error}"], else: []

    %{
      state
      | saw_result: true,
        authentication_failed: event["error"] == "authentication_failed",
        usage_limit: usage_limit(event, state),
        final_text: final_text,
        usage: usage,
        thinking_tokens: thinking_tokens,
        num_turns: num_turns,
        result_error: result_error,
        logs: Enum.concat([state.logs, error_logs, [result_log]])
    }
  end

  def handle_event(%__MODULE__{} = state, _unhandled_event) do
    state
  end

  @doc """
  The usage limit a turn ended on, as `%{type: window, resets_at: datetime}`, either of them nil when the CLI did not
  say, or nil when the turn did not end on one.
  """
  def usage_limit(%__MODULE__{usage_limit: limit}), do: limit

  @doc "Returns true if the run failed due to an error reported in result."
  def reported_failure?(%__MODULE__{result_error: err}), do: is_binary(err)

  @doc "Returns true if the run completed cleanly with a success result."
  def success?(%__MODULE__{saw_result: true, result_error: nil}), do: true
  def success?(%__MODULE__{}), do: false

  defp usage_limit(%{"api_error" => "usage_limit_reached"} = event, %__MODULE__{} = state) do
    case get_in(event, ["api_error_params", "rate_limit_info"]) do
      info when is_map(info) -> limit(info)
      _unsaid -> state.rate_limit || %{type: nil, resets_at: nil}
    end
  end

  defp usage_limit(_event, %__MODULE__{}), do: nil

  defp limit(info) do
    resets_at =
      case info["resetsAt"] || info["resets_at"] do
        seconds when is_integer(seconds) -> DateTime.from_unix!(seconds)
        _unknown -> nil
      end

    %{type: info["rateLimitType"], resets_at: resets_at}
  end

  defp process_assistant_block(%{"type" => "text", "text" => raw_text}, state, within) when is_binary(raw_text) do
    text = String.trim_trailing(raw_text)

    cond do
      text == "" ->
        state

      within == nil ->
        %{
          state
          | assistant_text: state.assistant_text <> text <> "\n",
            logs: Enum.concat(state.logs, String.split(text, "\n"))
        }

      true ->
        %{state | logs: Enum.concat(state.logs, Enum.map(String.split(text, "\n"), &tag(&1, within)))}
    end
  end

  defp process_assistant_block(%{"type" => "tool_use", "name" => name, "id" => id} = block, state, nil)
       when name in @subagent_tools and is_binary(id) do
    input = if is_map(block["input"]), do: block["input"], else: %{}
    type = one_line(input["subagent_type"]) || "general-purpose"
    description = one_line(input["description"]) || ""

    call = %{type: type, description: description, background?: input["run_in_background"] == true}
    state = %{state | subagent_calls: Map.put(state.subagent_calls, id, call)}
    append_log(state, String.trim_trailing("[subagent #{id}] #{type} · #{description}"))
  end

  defp process_assistant_block(%{"type" => "tool_use"} = block, state, within) do
    name = block["name"] || "tool"
    summary = ToolSummarizer.summarize_tool_input(name, block["input"])

    state =
      if is_binary(block["id"]), do: %{state | tool_names: Map.put(state.tool_names, block["id"], name)}, else: state

    log_line =
      if summary == "" do
        "[tool] #{name}"
      else
        "[tool] #{name} #{summary}"
      end

    append_log(state, tag(log_line, within))
  end

  defp process_assistant_block(_other_block, state, _within), do: state

  defp process_user_block(%{"type" => "tool_result", "tool_use_id" => id} = block, state, nil)
       when is_binary(id) and is_map_key(state.subagent_calls, id) do
    end_line = "[subagent end #{id}]"

    state =
      case state.subagent_calls[id] do
        %{background?: false} = call ->
          %{state | ended_subagents: [{call.type, call.description} | state.ended_subagents]}

        %{background?: true} ->
          state
      end

    if block["is_error"] == true,
      do: append_log(state, "#{end_line} #{ToolSummarizer.truncate(error_text(block["content"]), 300)}"),
      else: append_log(state, end_line)
  end

  defp process_user_block(%{"type" => "tool_result", "is_error" => true} = block, state, within) do
    detail = ToolSummarizer.truncate(error_text(block["content"]), 300)

    case state.tool_names[block["tool_use_id"]] do
      name when is_binary(name) -> append_log(state, tag("[tool error #{name}] #{detail}", within))
      nil -> append_log(state, tag("[tool error] #{detail}", within))
    end
  end

  defp process_user_block(_other_block, state, _within), do: state

  defp within(%{"parent_tool_use_id" => id}) when is_binary(id) and id != "", do: id
  defp within(_top_level), do: nil

  defp tag(line, nil), do: line
  defp tag(line, within), do: "[within #{within}] #{line}"

  defp one_line(value) when is_binary(value) do
    case value |> String.replace(~r/\s+/, " ") |> String.trim() do
      "" -> nil
      line -> line
    end
  end

  defp one_line(_missing), do: nil

  defp error_text(blocks) when is_list(blocks) do
    Enum.map_join(blocks, "\n", fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      _other_block -> ""
    end)
  end

  defp error_text(content) when is_binary(content), do: content
  defp error_text(content), do: inspect(content)

  defp maybe_update_conversation_id(state, session_id) when is_binary(session_id) and session_id != "" do
    if String.trim(session_id) == "" do
      state
    else
      %{state | conversation_id: session_id}
    end
  end

  defp maybe_update_conversation_id(state, _invalid_session_id), do: state

  defp append_log(state, line) do
    %{state | logs: Enum.concat(state.logs, [line])}
  end

  defp count_list(list) when is_list(list), do: length(list)
  defp count_list(_non_list), do: 0

  defp extract_usage(event, current_usage) do
    case event["usage"] do
      %{} = u -> usage_from(u)
      _missing_usage -> current_usage
    end
  end

  defp stream_usage(state, %{"id" => id, "usage" => %{} = usage}) when is_binary(id) do
    spent = usage_from(usage)
    streamed = state.streamed_usage |> Run.add_usage(spent) |> Run.add_usage(taken_back(state.message_usage[id]))

    %{
      state
      | message_usage: Map.put(state.message_usage, id, spent),
        streamed_usage: streamed,
        usage: Run.add_usage(state.base_usage, streamed)
    }
  end

  defp stream_usage(state, _message), do: state

  defp taken_back(nil), do: %Run.Usage{}

  defp taken_back(%Run.Usage{} = counted) do
    %Run.Usage{
      input_tokens: -counted.input_tokens,
      output_tokens: -counted.output_tokens,
      cache_read_input_tokens: -counted.cache_read_input_tokens,
      cache_creation_input_tokens: -counted.cache_creation_input_tokens
    }
  end

  defp usage_from(u) do
    %Run.Usage{
      input_tokens: to_int(u["input_tokens"]),
      output_tokens: to_int(u["output_tokens"]),
      cache_read_input_tokens: to_int(u["cache_read_input_tokens"]),
      cache_creation_input_tokens: to_int(u["cache_creation_input_tokens"])
    }
  end

  defp extract_thinking_tokens(event, current_tokens) do
    case get_in(event, ["usage", "output_tokens_details", "thinking_tokens"]) do
      num when is_integer(num) -> num
      str when is_binary(str) -> to_int(str)
      _other_or_nil -> current_tokens
    end
  end

  defp to_int(v) when is_integer(v), do: v
  defp to_int(v) when is_float(v), do: round(v)

  defp to_int(v) when is_binary(v) do
    case Integer.parse(v) do
      {num, _rest} -> num
      :error -> 0
    end
  end

  defp to_int(_other_val), do: 0
end
