defmodule Rail.Mcp.Utils.RunToolSubmitResult do
  @moduledoc false

  @tool %{
    "name" => "submit_result",
    "description" =>
      "Hand in this pass's result: the one JSON object your instructions describe, as `result`. Call it once, when " <>
        "you are done; a later call replaces the earlier result.",
    "inputSchema" => %{
      "type" => "object",
      "properties" => %{"result" => %{"type" => "object", "description" => "The result, as your instructions shape it."}},
      "required" => ["result"]
    }
  }

  @doc """
  The tool a pass hands its result in with, `{:tool, definition}`, or, called with the pass's `result_path` and the
  tool's arguments, writes the result there as JSON for the pass to read once its agent exits: `{:ok, text}` or
  `{:refused, text}`.
  """
  def run_tool_submit_result(:tool), do: {:tool, @tool}

  def run_tool_submit_result({result_path, %{"result" => %{} = result}}) when is_binary(result_path) do
    File.mkdir_p!(Path.dirname(result_path))
    temporary = "#{result_path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(temporary, Jason.encode!(result, pretty: true))
    File.rename!(temporary, result_path)
    {:ok, "Saved. Your result is handed in; there is nothing more to do."}
  end

  def run_tool_submit_result({_result_path, _arguments}) do
    {:refused, "submit_result takes `result`, the result as one JSON object. Nothing was saved."}
  end
end
