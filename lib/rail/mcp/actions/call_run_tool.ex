defmodule Rail.Mcp.Actions.CallRunTool do
  @moduledoc """
  Runs one tool for a turn, whoever holds it.

  `Rail.Mcp.Utils.McpTools.mcp_tools/1` says which tools Rail serves this run
  itself. Anything else is a proxied name (`<server name>__<tool>`), forwarded to
  its server on the issue's assigned user's connection.

  That register is the whole of the gate, so there is no second idea of who may
  call what: an engineer run calling `browser_connect` was offered no such tool, falls
  through to the proxy, and finds no server by that name either. The allowlist is
  rechecked here rather than trusted from `tools/list`, because an agent can call
  any name it likes.

  Each tool Rail serves is a `Rail.Mcp.Utils.RunTool*` of its own, so what is
  here is the dispatch and the log. Each call is logged as it is made rather than
  when it returns, so a run can be watched while it is still going. The page
  itself is driven by the agent's own scripts, which Rail does not see; what the
  panel shows of that is the tab.

  A line is filed under the namespace of the tool that wrote it - `[browser]`,
  `[qa]`, `[demo]` - so driving the page reads apart from reporting on it. A
  save or a round of questions is not logged at all: the transcript already shows the call.

  A tool that photographs the page answers with the picture as an image block
  beside its text.

  A refusal is the agent's to fix, so it comes back as one sentence naming each
  field; any other failure is Rail's own, and is said to be.
  """

  import Rail.Mcp.Utils.McpTools
  import Rail.Mcp.Utils.RunToolAskQuestions
  import Rail.Mcp.Utils.RunToolBrowserClose
  import Rail.Mcp.Utils.RunToolBrowserConnect
  import Rail.Mcp.Utils.RunToolBrowserProblems
  import Rail.Mcp.Utils.RunToolCarryScreen
  import Rail.Mcp.Utils.RunToolDemoCut
  import Rail.Mcp.Utils.RunToolDemoSay
  import Rail.Mcp.Utils.RunToolDemoStart
  import Rail.Mcp.Utils.RunToolDeviceConnect
  import Rail.Mcp.Utils.RunToolGetIssue
  import Rail.Mcp.Utils.RunToolKnowledgeSearch
  import Rail.Mcp.Utils.RunToolMacConnect
  import Rail.Mcp.Utils.RunToolMacRelease
  import Rail.Mcp.Utils.RunToolQaCheck
  import Rail.Mcp.Utils.RunToolQaPlan
  import Rail.Mcp.Utils.RunToolQaShot
  import Rail.Mcp.Utils.RunToolRunPlatformCheck
  import Rail.Mcp.Utils.RunToolSaveDemo
  import Rail.Mcp.Utils.RunToolSaveDesignOption
  import Rail.Mcp.Utils.RunToolSaveFinding
  import Rail.Mcp.Utils.RunToolSaveFixPlan
  import Rail.Mcp.Utils.RunToolSaveLearningProposal
  import Rail.Mcp.Utils.RunToolSavePlan
  import Rail.Mcp.Utils.RunToolSaveReport
  import Rail.Mcp.Utils.RunToolSaveReview
  import Rail.Mcp.Utils.RunToolSaveScreen
  import Rail.Mcp.Utils.RunToolSaveStageOutput
  import Rail.Mcp.Utils.RunToolSearchIssues
  import Rail.Mcp.Utils.RunToolSubmitResult
  import Rail.Mcp.Utils.RunToolSupportRead
  import Rail.Mcp.Utils.ToolAllowed
  import Rail.Mcp.Utils.WithUpstreamToken

  alias Rail.Mcp.Client
  alias Rail.Mcp.RunContext
  alias Rail.Mcp.Schemas.McpServer
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @unlogged [
    "ask_questions",
    "save_design_option",
    "save_plan",
    "save_finding",
    "save_review",
    "save_fix_plan",
    "save_report",
    "save_demo",
    "save_screen",
    "carry_screen",
    "save_stage_output",
    "save_learning_proposal"
  ]

  @doc """
  Runs `name` for `context` and returns what the agent should read:
  `{:error, {:refused, text}}` for a call the agent can fix, and
  `{:error, {:rail_failed, reason}}` when Rail could not run its own tool.
  """
  def call_run_tool(%RunContext{result_path: path}, "submit_result", arguments) when is_binary(path) do
    case run_tool_submit_result({path, arguments || %{}}) do
      {:ok, text} -> {:ok, %{"content" => [%{"type" => "text", "text" => text}]}}
      {:refused, text} -> {:error, {:refused, text}}
    end
  end

  def call_run_tool(%RunContext{} = context, name, arguments) when is_binary(name) do
    if Enum.any?(mcp_tools(context.role), &(&1["name"] == name)) do
      own(context, name, arguments)
    else
      proxy(context, name, arguments)
    end
  end

  def call_run_tool(_context, _name, _arguments), do: {:error, :unknown_tool}

  # The knowledge base is the project's, not a task's, so a triage pass with no task can search it.
  defp own(%RunContext{role: role} = context, "knowledge_search" = name, arguments) do
    arguments = arguments || %{}
    log(context, name, asked(name, arguments))

    {:ok, text} = run_tool_knowledge_search(role, arguments, [])
    {:ok, %{"content" => [%{"type" => "text", "text" => text}]}}
  end

  # Like the knowledge base, tickets need no task, and a role reads only its own project's.
  defp own(%RunContext{role: role} = context, name, arguments) when name in ["search_issues", "get_issue"] do
    arguments = arguments || %{}
    log(context, name, asked(name, arguments))

    {:ok, text} =
      if name == "search_issues",
        do: run_tool_search_issues(role, arguments, []),
        else: run_tool_get_issue(role, arguments, [])

    {:ok, %{"content" => [%{"type" => "text", "text" => text}]}}
  end

  defp own(%RunContext{} = context, name, arguments) do
    arguments = arguments || %{}
    line = asked(name, arguments)

    case task(context) do
      {:ok, task} ->
        if not answers_itself?(name), do: log(context, name, line)

        result = name |> run(task, arguments, stage: context.role.stage, os_process: context.os_process) |> refusal()

        if answers_itself?(name), do: log(context, name, said(name, line, result))

        case result do
          {:ok, text} -> {:ok, %{"content" => [%{"type" => "text", "text" => text}]}}
          {:ok, text, picture} -> {:ok, %{"content" => [%{"type" => "text", "text" => text}, image(picture)]}}
          {:refused, text} -> {:error, {:refused, text}}
          {:error, reason} -> {:error, {:rail_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:rail_failed, reason}}
    end
  end

  # A picture rides in the reply itself, so the agent sees it without a second call to read the file.
  defp image(jpeg), do: %{"type" => "image", "data" => Base.encode64(jpeg), "mimeType" => "image/jpeg"}

  defp refusal({:error, %Ecto.Changeset{} = changeset}), do: {:refused, sentence(changeset)}
  defp refusal(result), do: result

  # One sentence for every refusal: each field, the value given where it says
  # anything, and what is wrong with it.
  defp sentence(%Ecto.Changeset{} = changeset) do
    "Refused, nothing saved. " <> Enum.map_join(errors(changeset, nil), " ", fn {at, message} -> "#{at}: #{message}." end)
  end

  defp errors(%Ecto.Changeset{} = changeset, prefix) do
    own =
      for {field, {message, opts}} <- Enum.reverse(changeset.errors) do
        {at(prefix, field), describe(message, opts, Map.get(changeset.params || %{}, to_string(field)))}
      end

    nested =
      for {field, changes} <- changeset.changes,
          {%Ecto.Changeset{valid?: false} = child, at} <- children(at(prefix, field), changes),
          error <- errors(child, at),
          do: error

    own ++ nested
  end

  # An entry in a list is named by its place in it; a single embed by its field alone.
  defp children(at, changes) when is_list(changes), do: Enum.with_index(changes, &{&1, "#{at} #{&2 + 1}"})
  defp children(at, %Ecto.Changeset{} = child), do: [{child, at}]
  defp children(_at, _change), do: []

  defp at(nil, field), do: to_string(field)
  defp at(prefix, field), do: "#{prefix} #{field}"

  defp describe(message, opts, value) do
    case {opts[:enum], opts[:validation], opts[:type]} do
      {[_first | _rest] = allowed, _validation, _type} -> "#{shown(value)} is not one of #{Enum.join(allowed, ", ")}"
      {nil, :required, _type} -> "is required"
      {nil, :cast, :integer} -> "must be a whole number, got #{shown(value)}"
      {nil, :cast, :string} -> "must be text, got #{shown(value)}"
      {nil, :cast, {:array, _type}} -> "must be a list, got #{shown(value)}"
      {nil, :embed, {:array, _type}} -> "must be a list of entries, got #{shown(value)}"
      _other -> Regex.replace(~r/%{(\w+)}/, message, fn _whole, key -> to_string(opts[String.to_existing_atom(key)]) end)
    end
  end

  defp shown(value), do: inspect(value, printable_limit: 80, limit: 10)

  # Everything says what it is doing before it does it, because a tab that takes
  # ten seconds to open is ten seconds of a person watching nothing happen.
  #
  # These are logged once they answer: a plan, mark or filing can be refused and its
  # line must say so, `browser_problems` has nothing to say first, and a caption's or cut's time is the tool's.
  defp answers_itself?(name), do: name in ["qa_plan", "qa_check", "qa_shot", "browser_problems", "demo_say", "demo_cut"]

  # What the browser complained about, counted rather than quoted: the agent has
  # the list, and a watcher wants to know whether there was one.
  defp said("browser_problems", line, {:ok, text}) do
    case String.split(String.trim(text), "\n", trim: true) do
      ["Nothing since the last check."] -> line <> " none"
      problems -> "#{line} #{length(problems)} · #{hd(problems)}"
    end
  end

  # The caption is the agent's and the timestamp is Rail's, so the log carries the
  # words with the moment they landed on rather than the receipt the agent read.
  defp said("demo_say", line, {:ok, "Said at " <> said}), do: "#{hd(String.split(said, "."))} #{line}"
  defp said("demo_cut", line, {:ok, "Cut at " <> said}), do: "#{line} at #{hd(String.split(said, "."))}"

  defp said(_name, line, {:refused, _text}), do: line <> " · refused"

  defp said(_name, line, _result), do: line

  defp proxy(%RunContext{role: %{mcp_tools: mcp_tools}, user: user}, name, arguments) do
    with [server_name, tool] <- String.split(name, "__", parts: 2),
         true <- tool_allowed?(mcp_tools, server_name, tool),
         %McpServer{} = server <- Repo.get_by(McpServer, name: server_name, enabled: true) do
      with_upstream_token(user, server, &Client.call_tool(server.url, &1, tool, arguments || %{}))
    else
      _not_allowed -> {:error, :unknown_tool}
    end
  end

  defp asked("qa_plan", %{"checks" => checks}) when is_list(checks), do: "plan #{length(checks)} checks"
  defp asked("qa_check", %{"key" => key, "outcome" => outcome}), do: "check #{inspect(key)} #{outcome}"
  defp asked("qa_shot", %{"name" => name}) when is_binary(name), do: "shot #{inspect(name)}"
  defp asked("demo_say", %{"text" => text}), do: "say #{inspect(text)}"
  defp asked("demo_say", _arguments), do: "say"
  defp asked("demo_cut", _arguments), do: "cut"
  defp asked("run_platform_check", %{"platform" => platform, "command" => command}), do: "check #{platform}: #{command}"
  defp asked("knowledge_search", %{"query" => query}), do: "search #{inspect(query)}"
  defp asked("search_issues", %{"query" => query}), do: "search #{inspect(query)}"
  defp asked("search_issues", _arguments), do: "search"
  defp asked("get_issue", %{"identifier" => identifier}), do: "open #{inspect(identifier)}"
  defp asked("get_issue", _arguments), do: "open"
  defp asked(name, _arguments), do: name |> String.split("_", parts: 2) |> List.last()

  # A run that has not started has nowhere to write, which is every call made
  # while testing this rather than during a pass.
  defp log(%RunContext{}, name, _line) when name in @unlogged, do: :ok

  defp log(%RunContext{os_process: %{run_id: run_id}}, name, line) when is_binary(run_id) do
    Pipeline.append_run_events(run_id, nil, ["[#{namespace(name)}] " <> line])

    :ok
  end

  defp log(%RunContext{}, _name, _line), do: :ok

  # A tool Rail serves is named `<namespace>_<verb>`, and the namespace is what the log is filed under;
  # the ticket tools are named as agents know them from trackers, so they are filed by hand.
  defp namespace(name) when name in ["search_issues", "get_issue"], do: "issues"
  defp namespace(name), do: name |> String.split("_", parts: 2) |> hd()

  # Each of these owns whatever it needs, the browser included: the ones that are
  # about the pass rather than the page never open one, and a pass that writes
  # its checklist and then stops has still told the human what it meant to do.
  defp run("browser_connect", task, arguments, opts), do: run_tool_browser_connect(task, arguments, opts)
  defp run("browser_problems", task, arguments, opts), do: run_tool_browser_problems(task, arguments, opts)
  defp run("browser_close", task, arguments, opts), do: run_tool_browser_close(task, arguments, opts)
  defp run("qa_plan", task, arguments, opts), do: run_tool_qa_plan(task, arguments, opts)
  defp run("qa_check", task, arguments, opts), do: run_tool_qa_check(task, arguments, opts)
  defp run("qa_shot", task, arguments, opts), do: run_tool_qa_shot(task, arguments, opts)
  defp run("save_screen", task, arguments, opts), do: run_tool_save_screen(task, arguments, opts)
  defp run("carry_screen", task, arguments, opts), do: run_tool_carry_screen(task, arguments, opts)
  defp run("demo_start", task, arguments, opts), do: run_tool_demo_start(task, arguments, opts)
  defp run("demo_say", task, arguments, opts), do: run_tool_demo_say(task, arguments, opts)
  defp run("demo_cut", task, arguments, opts), do: run_tool_demo_cut(task, arguments, opts)
  defp run("save_design_option", task, arguments, opts), do: run_tool_save_design_option(task, arguments, opts)
  defp run("save_plan", task, arguments, opts), do: run_tool_save_plan(task, arguments, opts)
  defp run("save_finding", task, arguments, opts), do: run_tool_save_finding(task, arguments, opts)
  defp run("save_review", task, arguments, opts), do: run_tool_save_review(task, arguments, opts)
  defp run("save_fix_plan", task, arguments, opts), do: run_tool_save_fix_plan(task, arguments, opts)
  defp run("save_report", task, arguments, opts), do: run_tool_save_report(task, arguments, opts)

  defp run("save_stage_output", task, arguments, opts), do: run_tool_save_stage_output(task, arguments, opts)
  defp run("save_learning_proposal", task, arguments, opts), do: run_tool_save_learning_proposal(task, arguments, opts)

  defp run("save_demo", task, arguments, opts), do: run_tool_save_demo(task, arguments, opts)
  defp run("ask_questions", task, arguments, opts), do: run_tool_ask_questions(task, arguments, opts)
  defp run("support_read", task, arguments, opts), do: run_tool_support_read(task, arguments, opts)
  defp run("run_platform_check", task, arguments, opts), do: run_tool_run_platform_check(task, arguments, opts)
  defp run("device_connect", task, arguments, opts), do: run_tool_device_connect(task, arguments, opts)
  defp run("mac_connect", task, arguments, opts), do: run_tool_mac_connect(task, arguments, opts)
  defp run("mac_release", task, arguments, opts), do: run_tool_mac_release(task, arguments, opts)

  defp task(%RunContext{os_process: %{task_id: task_id}}) when is_binary(task_id) do
    case Pipeline.get_task(task_id) do
      {:ok, %Task{} = task} -> {:ok, task}
      {:error, :not_found} -> {:error, :no_task}
    end
  end

  defp task(%RunContext{}), do: {:error, :no_task}
end
