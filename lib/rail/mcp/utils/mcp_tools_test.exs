defmodule Rail.Mcp.Utils.McpToolsTest do
  use ExUnit.Case, async: true

  import Rail.Mcp.Utils.McpTools

  alias Rail.Roles.Schemas.Role

  setup do
    stages = [:plan, :engineer, :review_lead, :review, :qa, :demo, :triage]
    %{names: Map.new(stages, fn stage -> {stage, %Role{stage: stage} |> mcp_tools() |> Enum.map(& &1["name"])} end)}
  end

  # The engineer commits with git itself, and its turn ending is what hands the commits over.
  test "each stage that writes something is offered exactly its own save tool", %{names: names} do
    assert names[:plan] == [
             "browser_connect",
             "browser_problems",
             "browser_close",
             "save_design_option",
             "save_plan",
             "support_read",
             "ask_questions",
             "knowledge_search",
             "search_issues",
             "get_issue"
           ]

    assert names[:engineer] ==
             [
               "browser_connect",
               "browser_problems",
               "browser_close",
               "mac_connect",
               "mac_release",
               "run_platform_check",
               "save_report",
               "ask_questions",
               "knowledge_search",
               "search_issues",
               "get_issue"
             ]

    assert %Role{custom_stage: "License check"} |> mcp_tools() |> Enum.map(& &1["name"]) ==
             ["save_stage_output", "ask_questions", "knowledge_search", "search_issues", "get_issue"]
  end

  test "only the Plan, Engineer and Review leads are offered ask_questions, a list of prompts with options", %{
    names: names
  } do
    for_result = for({stage, offered} <- names, "ask_questions" in offered, do: stage)

    assert Enum.sort(for_result) ==
             [:engineer, :plan, :review_lead]

    for stage <- [:plan, :engineer, :review_lead] do
      assert %{
               "inputSchema" => %{
                 "required" => ["questions"],
                 "properties" => %{
                   "questions" => %{
                     "type" => "array",
                     "items" => %{
                       "type" => "object",
                       "required" => ["prompt"],
                       "properties" => %{
                         "prompt" => %{"type" => "string"},
                         "options" => %{"type" => "array", "items" => %{"type" => "string"}}
                       }
                     }
                   }
                 }
               }
             } = %Role{stage: stage} |> mcp_tools() |> Enum.find(&(&1["name"] == "ask_questions"))
    end
  end

  # The engineer drives it only to retake the screenshots the repository commits, such as a help center's, and Plan
  # only to see the screens it designs for as they render.
  test "each agent that checks a round is offered its own tools, and the four that drive the app a browser",
       %{names: names} do
    browser = ["browser_connect", "browser_problems", "browser_close"]

    assert Enum.sort(for({stage, tools} <- names, "browser_connect" in tools, do: stage)) ==
             [:demo, :engineer, :plan, :qa]

    # QA and the demo on iOS or Android drive a device instead.
    assert Enum.sort(for({stage, tools} <- names, "device_connect" in tools, do: stage)) == [:demo, :qa]

    assert names[:qa] ==
             browser ++
               [
                 "device_connect",
                 "mac_connect",
                 "mac_release",
                 "qa_plan",
                 "qa_check",
                 "qa_shot",
                 "save_screen",
                 "carry_screen",
                 "save_report",
                 "knowledge_search",
                 "search_issues",
                 "get_issue"
               ]

    assert names[:review] == ["save_report", "knowledge_search", "search_issues", "get_issue"]

    assert names[:demo] ==
             browser ++
               [
                 "device_connect",
                 "mac_connect",
                 "mac_release",
                 "demo_start",
                 "demo_say",
                 "demo_cut",
                 "save_demo",
                 "knowledge_search",
                 "search_issues",
                 "get_issue"
               ]
  end

  # An engineer builds and tests iOS or Android on the Mac, and QA and the demo drive its simulator there.
  test "only the engineer, QA and the demo are offered a Mac, which they say the platform of", %{names: names} do
    assert Enum.sort(for({stage, tools} <- names, "mac_connect" in tools, do: stage)) == [:demo, :engineer, :qa]
    assert Enum.sort(for({stage, tools} <- names, "mac_release" in tools, do: stage)) == [:demo, :engineer, :qa]

    assert %{"inputSchema" => %{"properties" => %{"platform" => %{"enum" => ["ios", "android"]}}}} =
             %Role{stage: :engineer} |> mcp_tools() |> Enum.find(&(&1["name"] == "mac_connect"))
  end

  # A person can ask for the picked design to change, which the review agent saves as Plan did.
  test "the review agent is offered the tools it saves findings, the review, the next plan and the design with",
       %{names: names} do
    assert names[:review_lead] ==
             [
               "save_finding",
               "save_fix_plan",
               "save_review",
               "save_design_option",
               "ask_questions",
               "knowledge_search",
               "search_issues",
               "get_issue"
             ]
  end

  test "save_report takes the whole report, for the agents nobody relays for", %{names: names} do
    for_result = for({stage, tools} <- names, "save_report" in tools, do: stage)
    assert Enum.sort(for_result) == [:engineer, :qa, :review]

    assert %{"inputSchema" => %{"properties" => %{"report" => %{"type" => "string"}}, "required" => ["report"]}} =
             %Role{stage: :qa} |> mcp_tools() |> Enum.find(&(&1["name"] == "save_report"))
  end

  test "only the Review lead is offered save_fix_plan", %{names: names} do
    assert for({stage, tools} <- names, "save_fix_plan" in tools, do: stage) == [:review_lead]
  end

  # One save_finding holds both kinds and a fix round's report, so it takes a code range, evidence and a fix alike.
  test "save_finding takes a code finding's range, a screen finding's steps, evidence and a fix's report" do
    assert %{
             "inputSchema" => %{
               "required" => ["key"],
               "properties" => %{
                 "file" => %{"type" => "string"},
                 "steps" => %{"type" => "array"},
                 "covered" => %{"type" => "array", "items" => %{"type" => "integer"}},
                 "left" => %{"type" => "array", "items" => %{"required" => ["place", "reason"]}},
                 "test" => %{"type" => "object", "required" => ["file", "name"]},
                 "files" => %{"type" => "array", "items" => %{"type" => "string"}},
                 "recommendation" => %{"enum" => ["fix", "skip", "new_issue"]},
                 "evidence" => %{
                   "type" => "array",
                   "items" => %{
                     "properties" => %{"path" => %{"type" => "string"}, "browser" => %{"type" => "string"}},
                     "required" => ["name", "kind"]
                   }
                 }
               }
             }
           } = %Role{stage: :review_lead} |> mcp_tools() |> Enum.find(&(&1["name"] == "save_finding"))
  end

  # Rail names the file, so a shot takes a caption and a browser and never a path.
  test "qa_shot takes what the picture shows, which browser and at what width, and nothing else" do
    assert %{"inputSchema" => %{"properties" => properties, "required" => ["name"]}} =
             %Role{stage: :qa} |> mcp_tools() |> Enum.find(&(&1["name"] == "qa_shot"))

    assert %{
             "name" => %{"type" => "string"},
             "browser" => %{"type" => "string"},
             "width" => %{"type" => "integer", "minimum" => 320, "maximum" => 1920}
           } = properties

    assert map_size(properties) == 3
  end

  # The key is what pairs a state's pictures across rounds, and Rail names the file.
  test "save_screen takes the state's key, what it shows, which browser and at what width, and never a path" do
    assert %{
             "inputSchema" => %{
               "properties" => %{"key" => %{"type" => "string"}, "label" => %{"type" => "string"}} = properties,
               "required" => ["key", "label"]
             }
           } = %Role{stage: :qa} |> mcp_tools() |> Enum.find(&(&1["name"] == "save_screen"))

    assert Map.keys(properties) == ["browser", "key", "label", "width"]
  end

  # A carried state keeps its picture, so there is nothing to photograph or label.
  test "carry_screen takes only the state's key" do
    assert %{"inputSchema" => %{"properties" => properties, "required" => ["key"]}} =
             %Role{stage: :qa} |> mcp_tools() |> Enum.find(&(&1["name"] == "carry_screen"))

    assert Map.keys(properties) == ["key"]
  end

  test "a stage with no output of its own is offered only the knowledge base and the project's tickets", %{names: names} do
    assert names[:triage] == ["knowledge_search", "search_issues", "get_issue"]

    # Product, design and architect run inside Plan, on its tools; no run holds those roles now.
  end

  # The one-shot curator passes reach no MCP tools, so only the curator's run on a task can save a proposal.
  test "only the curator is offered save_learning_proposal, which takes a rule's own fields", %{names: names} do
    assert %Role{stage: :curator} |> mcp_tools() |> Enum.map(& &1["name"]) ==
             ["save_learning_proposal", "knowledge_search", "search_issues", "get_issue"]

    for {_stage, offered} <- names, do: refute("save_learning_proposal" in offered)

    %{"inputSchema" => %{"properties" => properties}} =
      %Role{stage: :curator} |> mcp_tools() |> Enum.find(&(&1["name"] == "save_learning_proposal"))

    assert %{
             "action" => %{"enum" => ["add", "rewrite", "retire"]},
             "kind" => %{"enum" => ["convention" | _kinds]},
             "roles" => %{"type" => "array", "items" => %{"enum" => ["plan" | _roles]}}
           } = properties

    refute "curator" in properties["roles"]["items"]["enum"]
  end

  test "save_plan takes the ticket, the plan and the design option it is written for, none of them required" do
    schema = %Role{stage: :plan} |> mcp_tools() |> Enum.find(&(&1["name"] == "save_plan")) |> Map.fetch!("inputSchema")

    assert %{
             "title" => _title,
             "description" => _description,
             "priority" => %{"enum" => ["urgent", "high", "medium", "low"]},
             "estimate" => %{"type" => "integer"},
             "plan" => _plan,
             "design" => %{"type" => "string"}
           } = schema["properties"]

    refute Map.has_key?(schema, "required")
  end

  test "every role stage is offered knowledge_search, search_issues and get_issue" do
    for stage <- Role.canonical_stages(), name <- ["knowledge_search", "search_issues", "get_issue"] do
      assert Enum.any?(mcp_tools(%Role{stage: stage}), &(&1["name"] == name))
    end
  end

  test "search_issues takes the problem as its query, and get_issue the ticket's identifier" do
    tools = mcp_tools(%Role{stage: :triage})

    assert %{"inputSchema" => %{"properties" => %{"query" => %{"type" => "string"}}, "required" => ["query"]}} =
             Enum.find(tools, &(&1["name"] == "search_issues"))

    assert %{"inputSchema" => %{"properties" => %{"identifier" => %{"type" => "string"}}, "required" => ["identifier"]}} =
             Enum.find(tools, &(&1["name"] == "get_issue"))
  end
end
