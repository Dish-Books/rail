defmodule Rail.Mcp.Actions.CallRunToolTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Mcp
  alias Rail.Mcp.RunContext
  alias Rail.Mcp.Schemas.McpConnection
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools
  alias Rail.Tools.Schemas.BrowserSession
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users

  # The smallest plan the structure allows: one decision, one card and one criterion, and no data changes.
  @plan """
  ## Implementation plan

  ### Approach

  Extend the module.

  ### Decisions

  - Decision: one module changes.

  ### Changes

  #### `lib/rail.ex`

  Extends the module.

  Why: it is where the change goes.

  ```elixir sketch
  def go, do: :ok
  ```

  ### Acceptance criteria

  - 1: `lib/rail.ex`

  ### Verification

  - `lib/rail_test.exs`: covers the extension.
  """

  setup do
    # A role's prompt is read from the project's clone, which another test may have made, so reading it here
    # would spawn git: these see no prompt file on the default branch, as when there is no clone.
    stub(Rail.Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)

    id = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{github_id: "crt_gh_#{id}", login: "crt_#{id}", email: "crt_#{id}@example.com"})

    {:ok, linear} =
      Mcp.create_server(system_scope(), %{
        name: "crt_linear",
        url: "https://linear.example.com/mcp",
        token_endpoint: "https://auth.example.com/token",
        client_id: "client_1"
      })

    Repo.insert!(%McpConnection{
      user_id: user.id,
      mcp_server_id: linear.id,
      access_token: "at_old",
      refresh_token: "rt_1",
      expires_at: DateTime.shift(DateTime.utc_now(), hour: 1)
    })

    {:ok, _open} =
      Mcp.create_server(system_scope(), %{
        name: "crt_open",
        url: "https://open.example.com/mcp",
        auth: :none
      })

    {:ok, _off} =
      Mcp.create_server(system_scope(), %{
        name: "crt_off",
        url: "https://off.example.com/mcp",
        auth: :none,
        enabled: false
      })

    Req.Test.stub(Mcp, fn conn ->
      cond do
        conn.host == "auth.example.com" ->
          Req.Test.json(conn, %{"access_token" => "at_new"})

        Plug.Conn.get_req_header(conn, "authorization") == ["Bearer at_old"] ->
          Plug.Conn.send_resp(conn, 401, "")

        true ->
          case conn |> Req.Test.raw_body() |> Jason.decode!() do
            %{"method" => "notifications/initialized"} ->
              Plug.Conn.send_resp(conn, 202, "")

            %{"method" => "initialize", "id" => id} ->
              Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => id, "result" => %{}})

            %{"method" => "tools/call", "id" => id, "params" => params} ->
              Req.Test.json(conn, %{
                "jsonrpc" => "2.0",
                "id" => id,
                "result" => %{"content" => [%{"type" => "text", "text" => Jason.encode!(params)}]}
              })
          end
      end
    end)

    context = %RunContext{role: %Role{mcp_tools: ["crt_linear__get_issue", "crt_open__*", "crt_off__*"]}, user: user}

    %{context: context}
  end

  test "forwards an allowed call to its server under the tool's own name", %{context: context} do
    expected = Jason.encode!(%{"name" => "echo", "arguments" => %{}})

    assert {:ok, %{"content" => [%{"text" => ^expected}]}} = Mcp.call_run_tool(context, "crt_open__echo", nil)
  end

  test "refreshes the assignee's rejected token and retries", %{context: context} do
    expected = Jason.encode!(%{"name" => "get_issue", "arguments" => %{"id" => "RAIL-1"}})

    assert {:ok, %{"content" => [%{"text" => ^expected}]}} =
             Mcp.call_run_tool(context, "crt_linear__get_issue", %{"id" => "RAIL-1"})
  end

  test "refuses names the role does not allow or that reach no enabled server", %{context: context} do
    assert {:error, :unknown_tool} = Mcp.call_run_tool(context, "crt_linear__delete_issue", %{})
    assert {:error, :unknown_tool} = Mcp.call_run_tool(context, "no_prefix", %{})
    assert {:error, :unknown_tool} = Mcp.call_run_tool(context, "crt_off__anything", %{})
    assert {:error, :unknown_tool} = Mcp.call_run_tool(context, nil, %{})
  end

  test "a triage pass calls only what an admin allowed its role, on the triage user's connection", %{
    context: %{user: user},
    project: project
  } do
    assert {:ok, %Role{mcp_tools: []} = triage} = Roles.get_role(project_id: project.id, stage: :triage)
    assert {:error, :unknown_tool} = Mcp.call_run_tool(%RunContext{role: triage, user: user}, "crt_open__echo", %{})

    {:ok, allowed} = Roles.update_role(system_scope(), triage, %{mcp_tools: ["crt_linear__get_issue"]})
    context = %RunContext{os_process: nil, role: allowed, user: user}
    expected = Jason.encode!(%{"name" => "get_issue", "arguments" => %{"id" => "RAIL-1"}})

    assert {:ok, %{"content" => [%{"text" => ^expected}]}} =
             Mcp.call_run_tool(context, "crt_linear__get_issue", %{"id" => "RAIL-1"})

    assert {:error, :unknown_tool} = Mcp.call_run_tool(context, "crt_open__echo", %{})
  end

  describe "the save tools Rail serves each stage" do
    setup %{project: project} do
      {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Call Run Save"})
      {:ok, task} = Pipeline.create_task(issue, :review)
      on_exit(fn -> File.rm_rf(task.scratch_path) end)

      # Plan saves an option only once a browser has opened on the app, so these reach the save as one would.
      Repo.insert!(%BrowserSession{
        task_id: task.id,
        name: "plan",
        status: :finished,
        started_at: DateTime.utc_now(),
        signed_in_at: DateTime.utc_now()
      })

      {:ok, role} = Roles.get_role(project_id: project.id, stage: :review_lead)

      {:ok, run} =
        Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

      os_process =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: task.id,
          stream_path: Path.join(task.scratch_path, "stream.ndjson"),
          status: :running,
          started_at: DateTime.utc_now()
        })

      finding = %{
        "key" => "round-query-scope",
        "kind" => "code",
        "raised_by" => "code_reviewer",
        "title" => "The round reads other tasks",
        "problem" => "The query has no task filter.",
        "file" => "lib/a.ex",
        "line" => 88,
        "fix" => "Scope the query to the task.",
        "why" => "Another task's rows leak in.",
        "rule" => "Every query is scoped to its task.",
        "severity" => "minor",
        "recommendation" => "fix",
        "places" => [%{"file" => "lib/a.ex", "line" => 88, "label" => "list/1"}],
        "evidence" => [%{"name" => "The query", "kind" => "code", "file" => "lib/a.ex", "line" => 88}]
      }

      %{task: task, run: run, finding: finding, lead: %RunContext{os_process: os_process, role: role, user: nil}}
    end

    test "a Review lead run calling another stage's save tool is told there is no such tool", %{lead: lead} do
      assert {:error, :unknown_tool} = Mcp.call_run_tool(lead, "save_ticket", %{"title" => "T", "description" => "D"})
    end

    test "a malformed finding is refused naming each field, and the corrected call is saved", %{
      lead: lead,
      finding: finding,
      task: task
    } do
      refused =
        ~s(Refused, nothing saved. severity: "high" is not one of blocker, major, minor, nit. ) <>
          ~s(line: must be a whole number, got "88-94". ) <>
          "file: a code finding's Where is the `file` and `line` it is in."

      assert {:error, {:refused, ^refused}} =
               Mcp.call_run_tool(lead, "save_finding", Map.merge(finding, %{"severity" => "high", "line" => "88-94"}))

      assert Pipeline.list_findings(task) == []

      assert {:ok,
              %{
                "content" => [%{"text" => "Saved finding round-query-scope (minor) in round 1 with 1 piece of evidence."}]
              }} =
               Mcp.call_run_tool(lead, "save_finding", finding)

      assert [%Finding{key: "round-query-scope", line: 88}] = Pipeline.list_findings(task)
    end

    test "a field left out is said to be required, and one Rail does not take is ignored", %{lead: lead} do
      assert {:error, {:refused, refused}} =
               Mcp.call_run_tool(lead, "save_finding", %{"key" => "k", "decision" => "skip"})

      assert refused =~ "title: is required."
      assert refused =~ "severity: is required."
      refute refused =~ "decision"
    end

    test "a message no rule spells out is passed on with its values filled in", %{lead: lead, finding: finding} do
      assert {:error, {:refused, "Refused, nothing saved. title: should be at most 90 character(s)."}} =
               Mcp.call_run_tool(lead, "save_finding", Map.put(finding, "title", String.duplicate("t", 91)))
    end

    test "a value of the wrong kind says what kind it wanted", %{lead: lead, finding: finding} do
      assert {:error, {:refused, refused}} =
               Mcp.call_run_tool(
                 lead,
                 "save_finding",
                 Map.merge(finding, %{"title" => 7, "steps" => "open it", "places" => "the list page"})
               )

      assert refused =~ "title: must be text, got 7."
      assert refused =~ ~s(steps: must be a list, got "open it".)
      assert refused =~ ~s(places: must be a list of entries, got "the list page".)
    end

    test "a refusal inside a list names the entry it was in", %{lead: lead, finding: finding} do
      assert {:error, {:refused, "Refused, nothing saved. places 2 file: " <> _rest}} =
               Mcp.call_run_tool(lead, "save_finding", Map.update!(finding, "places", &[hd(&1), %{"label" => "nowhere"}]))
    end

    test "a refused evidence entry names the entry and what is wrong", %{lead: lead, finding: finding} do
      escape = %{"name" => "passwd", "kind" => "log", "path" => "../../../../etc/passwd"}

      assert {:error, {:refused, "Refused, nothing saved. evidence 1 path: cannot climb out of the QA directory."}} =
               Mcp.call_run_tool(lead, "save_finding", Map.put(finding, "evidence", [escape]))
    end

    test "a refusal inside a single embed names the embed it was in", %{project: project, task: task} do
      {:ok, plan_role} = Roles.get_role(project_id: project.id, stage: :plan)
      plan = %RunContext{os_process: %OsProcess{task_id: task.id}, role: plan_role, user: nil}

      assert {:error, {:refused, refused}} = Mcp.call_run_tool(plan, "save_plan", %{"plan" => @plan})

      assert refused =~ "ticket title: is required."
      assert refused =~ "ticket description: is required."
    end

    test "a field that should be a list says so", %{project: project, task: task} do
      {:ok, plan_role} = Roles.get_role(project_id: project.id, stage: :plan)
      plan = %RunContext{os_process: %OsProcess{task_id: task.id}, role: plan_role, user: nil}

      assert {:error, {:refused, refused}} =
               Mcp.call_run_tool(plan, "save_design_option", %{
                 "key" => "k",
                 "title" => "T",
                 "summary" => "S",
                 "good_at" => "fast"
               })

      assert refused =~ ~s(good_at: must be a list, got "fast".)
    end

    test "each stage's save tool reaches its own save", %{project: project, task: task, lead: lead} do
      context = fn stage ->
        {:ok, role} = Roles.get_role(project_id: project.id, stage: stage)
        %RunContext{os_process: %OsProcess{task_id: task.id}, role: role, user: nil}
      end

      assert {:ok,
              %{"content" => [%{"text" => "Ticket saved: One round. No implementation plan is saved yet." <> _rest}]}} =
               Mcp.call_run_tool(context.(:plan), "save_plan", %{"title" => "One round", "description" => "Body."})

      assert {:ok,
              %{
                "content" => [
                  %{"text" => "Ticket saved: One round. Plan saved, written for no design option yet." <> _rest}
                ]
              }} =
               Mcp.call_run_tool(context.(:plan), "save_plan", %{"plan" => @plan})

      assert {:ok, %{"content" => [%{"text" => "Write-up saved: One round."}]}} =
               Mcp.call_run_tool(context.(:demo), "save_demo", %{"title" => "One round", "summary" => "Shown."})

      # The engineer commits with git and its turn ending hands the work over, so no tool does either.
      assert {:error, :unknown_tool} =
               Mcp.call_run_tool(context.(:engineer), "commit", %{"message" => "CRS-1: the change"})

      assert {:error, :unknown_tool} = Mcp.call_run_tool(context.(:engineer), "request_merge", %{})
      assert {:error, :unknown_tool} = Mcp.call_run_tool(lead, "commit", %{"message" => "Scope the round query"})
    end

    # A runner passes on only the fields it lists, so one its schema offers and the list lacks never reaches the save.
    test "every field a save tool offers reaches its save", %{task: task} do
      test_pid = self()

      saves = [
        {:plan, "save_design_option", :save_design_option},
        {:plan, "save_plan", :save_plan},
        {:review_lead, "save_finding", :save_finding},
        {:review_lead, "save_fix_plan", :save_fix_plan},
        {:demo, "save_demo", :save_demo}
      ]

      dropped =
        for {stage, name, save} <- saves, reduce: [] do
          dropped ->
            context = %RunContext{os_process: %OsProcess{task_id: task.id}, role: %Role{stage: stage, mcp_tools: []}}
            {:ok, offered} = Mcp.list_run_tools(context)
            %{"inputSchema" => %{"properties" => properties}} = Enum.find(offered, &(&1["name"] == name))

            refused = {:error, Ecto.Changeset.change({%{}, %{}})}

            # The demo's save also takes the recorder's process, whose platform says which device recorded it.
            if save == :save_demo do
              expect(Pipeline, save, fn _task, attrs, %OsProcess{} ->
                send(test_pid, {:saved, name, attrs})
                refused
              end)
            else
              expect(Pipeline, save, fn _task, attrs ->
                send(test_pid, {:saved, name, attrs})
                refused
              end)
            end

            {:error, {:refused, _nothing_saved}} =
              Mcp.call_run_tool(context, name, Map.new(properties, &{elem(&1, 0), 1}))

            assert_received {:saved, ^name, passed}

            dropped ++ for field <- Map.keys(properties), not Map.has_key?(passed, field), do: {name, field}
        end

      # A round of questions is a list, so what has to land is each entry's fields.
      context = %RunContext{os_process: %OsProcess{task_id: task.id}, role: %Role{stage: :engineer, mcp_tools: []}}
      {:ok, offered} = Mcp.list_run_tools(context)

      %{"inputSchema" => %{"properties" => %{"questions" => %{"items" => %{"properties" => properties}}}}} =
        Enum.find(offered, &(&1["name"] == "ask_questions"))

      stub(Pipeline, :get_run, fn _id -> {:ok, %Rail.Pipeline.Schemas.Run{}} end)

      expect(Pipeline, :ask_questions, fn _run, [entry] ->
        send(test_pid, {:asked, entry})
        {:error, []}
      end)

      {:error, {:refused, _nothing_asked}} =
        Mcp.call_run_tool(context, "ask_questions", %{"questions" => [Map.new(properties, &{elem(&1, 0), 1})]})

      assert_received {:asked, passed}

      assert dropped ++ for(field <- Map.keys(properties), not Map.has_key?(passed, field), do: field) == []
    end

    test "a fix report naming no test is refused naming `test`, and the finding stays to be fixed", %{
      lead: lead,
      run: run,
      finding: finding,
      task: task
    } do
      {:ok, _raised} = Mcp.call_run_tool(lead, "save_finding", finding)
      {:ok, _finished} = Pipeline.update_run(run, %{status: :finished, finished_at: DateTime.utc_now()})
      [raised] = Pipeline.list_findings(task)
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), raised, :fix)

      report = %{"key" => "round-query-scope", "status" => "fixed", "covered" => [1], "files" => ["lib/a.ex"]}

      assert {:error,
              {:refused, "Refused, nothing saved. test: is the `file` and `name` of the test that failed before the fix."}} =
               Mcp.call_run_tool(lead, "save_finding", report)

      assert [%Finding{key: "round-query-scope", status: :open, decision: :fix}] = Pipeline.list_findings(task)
    end

    test "a lead's save_fix_plan saves the plan a Send made due", %{lead: lead, task: task} do
      task = Repo.preload(task, :issue)
      File.mkdir_p!(Path.join(task.scratch_path, "fix_plans"))

      File.write!(
        Path.join([task.scratch_path, "fix_plans", "#{task.issue.identifier}.json"]),
        Jason.encode!(%{round: 1, findings: [], comments: [%{number: 1, kind: "diff", text: "Why?"}]})
      )

      assert {:ok, %{"content" => [%{"text" => "Fix plan saved as version 1" <> _rest}]}} =
               Mcp.call_run_tool(lead, "save_fix_plan", %{"plan" => "### What changes\n\n#### Comment 1\n\nAnswered."})

      assert %{version: 1, plan: "### What changes" <> _rest} = Pipeline.read_fix_plan(task)
    end

    test "saves and their refusals append nothing to the run's log", %{lead: lead, run: run, task: task} do
      {:ok, _closed} = Mcp.call_run_tool(lead, "save_review", %{})
      {:error, {:refused, _refused}} = Mcp.call_run_tool(lead, "save_finding", %{})

      assert Pipeline.list_run_events(run) == []
      assert [%{round: 1}] = task |> Repo.preload(:issue) |> Pipeline.read_review()
    end
  end

  describe "ask_questions" do
    setup %{project: project} do
      task = learnings_task(project, "CRQ-1")
      {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)

      {:ok, run} =
        Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

      context = %RunContext{os_process: %OsProcess{run_id: run.id, task_id: task.id}, role: role}
      %{context: context, task: task, run: run}
    end

    test "an Engineer run's round, as Jason decodes it, is filed on the run and logs no line", %{
      context: context,
      task: task,
      run: %{id: run_id} = run
    } do
      arguments =
        Jason.decode!(
          ~s({"questions": [{"prompt": "Which database?", "options": ["Postgres", "SQLite"]}, {"prompt": "Behind a flag?"}]})
        )

      assert {:ok, %{"content" => [%{"text" => "Asked 2 questions. " <> _rest}]}} =
               Mcp.call_run_tool(context, "ask_questions", arguments)

      assert [
               %Question{run_id: ^run_id, status: :asked, prompt: "Which database?", options: ["Postgres", "SQLite"]},
               %Question{run_id: ^run_id, status: :asked, prompt: "Behind a flag?", options: []}
             ] = Pipeline.list_questions(task, order_by: [asc: :inserted_at, asc: :id])

      assert Pipeline.list_run_events(run) == []
    end

    test "a role it is not offered to falls through to the proxy and finds nothing", %{context: context, project: project} do
      {:ok, qa} = Roles.get_role(project_id: project.id, stage: :qa)

      assert {:error, :unknown_tool} =
               Mcp.call_run_tool(%{context | role: qa}, "ask_questions", %{
                 "questions" => [%{"prompt" => "Which database?"}]
               })
    end
  end

  describe "knowledge_search" do
    setup %{project: project} do
      task = learnings_task(project, "KNS-1")
      {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)

      {:ok, run} =
        Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

      near =
        learning(project, %{rule: "Filters live in the URL", why: "So a view can be linked", kind: :convention},
          embedding: [1.0]
        )

      learning(project, %{rule: "Reviewers only", kind: :calibration, roles: [:review]}, embedding: [1.0])

      context = %RunContext{os_process: %OsProcess{run_id: run.id, task_id: task.id}, role: role}
      %{context: context, run: run, near: near}
    end

    test "a run gets the rules for its project and role, nearest first, and the call is logged", %{
      context: context,
      run: run,
      near: near
    } do
      stub_vertex(%{"filters" => vector([1.0])})

      expected = "- `#{near.id}` Convention: Filters live in the URL\n  Why: So a view can be linked"

      assert {:ok, %{"content" => [%{"type" => "text", "text" => ^expected}]}} =
               Mcp.call_run_tool(context, "knowledge_search", %{"query" => "where do filters go"})

      assert Enum.any?(Pipeline.list_run_events(run), &(&1.line == ~s([knowledge] search "where do filters go")))
    end

    test "a triage pass, which has no task, can search too", %{project: project} do
      stub_vertex(%{"filters" => vector([1.0])})
      {:ok, triage} = Roles.get_role(project_id: project.id, stage: :triage)

      assert {:ok, %{"content" => [%{"text" => "- `lrn_" <> _rest}]}} =
               Mcp.call_run_tool(%RunContext{os_process: nil, role: triage}, "knowledge_search", %{"query" => "filters"})
    end

    test "a missing query, nothing near, or a search that cannot run each answer in a sentence", %{context: context} do
      assert {:ok, %{"content" => [%{"text" => "knowledge_search needs a `query`" <> _rest}]}} =
               Mcp.call_run_tool(context, "knowledge_search", nil)

      assert {:ok, %{"content" => [%{"text" => "knowledge_search needs a `query`" <> _rest}]}} =
               Mcp.call_run_tool(context, "knowledge_search", %{"query" => "  "})

      assert {:ok, %{"content" => [%{"text" => "The knowledge base cannot be searched right now." <> _rest}]}} =
               Mcp.call_run_tool(context, "knowledge_search", %{"query" => "filters"})

      stub_vertex()
      Repo.update_all(Rail.Learnings.Schemas.Learning, set: [embedding: nil])

      assert {:ok, %{"content" => [%{"text" => "No rule this project has learned matches that."}]}} =
               Mcp.call_run_tool(context, "knowledge_search", %{"query" => "filters"})
    end
  end

  describe "search_issues and get_issue" do
    setup do
      [local, other] =
        for name <- ["Searched", "Elsewhere"] do
          key = "CRS#{System.unique_integer([:positive])}"

          {:ok, project} =
            Projects.create_project(system_scope(), %{
              name: name,
              github_repo: "example/#{key}",
              github_installation_id: 1,
              key: key,
              default_branch: "main",
              clone_path: "/tmp/#{key}"
            })

          project
        end

      triage = %RunContext{os_process: nil, role: %Role{stage: :triage, project_id: local.id, mcp_tools: []}}
      %{local: local, other: other, triage: triage}
    end

    test "a triage pass, which has no task, gets its project's nearest tickets with their identifier, title and status",
         %{local: local, other: other, triage: triage} do
      {:ok, %Issue{id: near_id, identifier: near}} =
        Issues.create_issue(system_scope(), local, %{title: "Rows show no wait time"})

      {:ok, %Issue{id: done_id, identifier: done}} =
        Issues.create_issue(system_scope(), local, %{title: "Queue order by age"})

      {:ok, %Issue{id: elsewhere_id}} = Issues.create_issue(system_scope(), other, %{title: "Rows show no wait time"})

      for {id, components} <- [{near_id, [1.0]}, {done_id, [1.0, 1.0]}, {elsewhere_id, [1.0]}] do
        Repo.update_all(from(i in Issue, where: i.id == ^id), set: [embedding: Pgvector.new(vector(components))])
      end

      Repo.update_all(from(i in Issue, where: i.id == ^done_id), set: [state: :done])
      stub_vertex(%{"waiting" => vector([1.0])})
      expected = "- `#{near}` Rows show no wait time · Todo\n- `#{done}` Queue order by age · Done"

      assert {:ok, %{"content" => [%{"type" => "text", "text" => ^expected}]}} =
               Mcp.call_run_tool(triage, "search_issues", %{"query" => "how long each item has been waiting"})
    end

    test "a missing query, no embedded ticket, or Vertex being down each answer in a sentence", %{triage: triage} do
      assert {:ok, %{"content" => [%{"text" => "search_issues needs a `query`" <> _rest}]}} =
               Mcp.call_run_tool(triage, "search_issues", nil)

      assert {:ok, %{"content" => [%{"text" => "search_issues needs a `query`" <> _rest}]}} =
               Mcp.call_run_tool(triage, "search_issues", %{"query" => " "})

      stub_vertex_down()

      assert {:ok, %{"content" => [%{"text" => "Ticket search is unavailable right now. Nothing was searched."}]}} =
               Mcp.call_run_tool(triage, "search_issues", %{"query" => "wait times"})

      stub_vertex()

      assert {:ok, %{"content" => [%{"text" => "No ticket in this project can be searched by meaning yet."}]}} =
               Mcp.call_run_tool(triage, "search_issues", %{"query" => "wait times"})
    end

    test "get_issue opens a ticket by its number with its comments oldest first", %{local: local, triage: triage} do
      {:ok, %Issue{identifier: identifier, number: number, url: url} = issue} =
        Issues.create_issue(system_scope(), local, %{title: "Rows show no wait time", description: "Up next lists none."})

      scope = user_scope(project_ids: [local.id])
      {:ok, issue} = Issues.edit_issue(scope, issue, %{"priority" => "high", "estimate" => 3})
      {:ok, _first} = Issues.comment(scope, issue, %{body: "First look."})
      {:ok, _second} = Issues.comment(system_scope(), issue, %{body: "Second look."})

      assert {:ok, %{"content" => [%{"type" => "text", "text" => text}]}} =
               Mcp.call_run_tool(triage, "get_issue", %{"identifier" => "#{number}"})

      assert String.starts_with?(text, """
             # `#{identifier}` Rows show no wait time

             - Status: Todo
             - Priority: High
             - Estimate: 3
             - URL: #{url}

             ## Description

             Up next lists none.

             ## Comments
             """)

      assert text =~ ~r/### \S.* · \d{4}-\d\d-\d\d \d\d:\d\d UTC\n\nFirst look\.\n\n### Rail · .*\n\nSecond look\./
    end

    test "get_issue on a ticket with no description or comments says so", %{local: local, triage: triage} do
      {:ok, %Issue{identifier: identifier}} = Issues.create_issue(system_scope(), local, %{title: "Bare"})

      assert {:ok, %{"content" => [%{"text" => text}]}} =
               Mcp.call_run_tool(triage, "get_issue", %{"identifier" => String.downcase(identifier)})

      assert text =~ "- Estimate: None\n"
      assert text =~ "## Description\n\nNo description.\n\n## Comments\n\nNo comments.\n"
    end

    test "get_issue finds nothing of another project's, and says what it needs without an identifier", %{
      other: other,
      triage: triage
    } do
      {:ok, %Issue{identifier: identifier}} = Issues.create_issue(system_scope(), other, %{title: "Elsewhere"})
      expected = "No ticket #{identifier} in this project."

      assert {:ok, %{"content" => [%{"text" => ^expected}]}} =
               Mcp.call_run_tool(triage, "get_issue", %{"identifier" => identifier})

      assert {:ok, %{"content" => [%{"text" => "get_issue needs an `identifier`" <> _rest}]}} =
               Mcp.call_run_tool(triage, "get_issue", %{"identifier" => ""})

      assert {:ok, %{"content" => [%{"text" => "get_issue needs an `identifier`" <> _rest}]}} =
               Mcp.call_run_tool(triage, "get_issue", nil)
    end

    test "each call is logged under issues", %{project: project, local: local} do
      task = learnings_task(project, "CRS-1")
      {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)

      {:ok, run} =
        Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

      context = %RunContext{
        os_process: %OsProcess{run_id: run.id, task_id: task.id},
        role: %{role | project_id: local.id}
      }

      stub_vertex()

      {:ok, _searched} = Mcp.call_run_tool(context, "search_issues", %{"query" => "wait times"})
      {:ok, _unsearched} = Mcp.call_run_tool(context, "search_issues", %{})
      {:ok, _opened} = Mcp.call_run_tool(context, "get_issue", %{"identifier" => "12"})
      {:ok, _unopened} = Mcp.call_run_tool(context, "get_issue", %{})

      assert [
               ~s([issues] search "wait times"),
               "[issues] search",
               ~s([issues] open "12"),
               "[issues] open"
             ] = run |> Pipeline.list_run_events() |> Enum.map(& &1.line) |> Enum.filter(&(&1 =~ "[issues]"))
    end
  end

  describe "the platform tools" do
    setup %{project: project} do
      task = learnings_task(project, "CRP-1")
      {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)
      {:ok, qa} = Roles.get_role(project_id: project.id, stage: :qa)

      {:ok, run} =
        Pipeline.create_run(%{task_id: task.id, role_id: engineer.id, status: :running, started_at: DateTime.utc_now()})

      os_process = %OsProcess{run_id: run.id, task_id: task.id}

      %{
        engineer: %RunContext{os_process: os_process, role: engineer},
        qa: %RunContext{os_process: os_process, role: qa},
        run: run
      }
    end

    test "the engineer's platform check runs, and its line says which platform and command", %{
      engineer: engineer,
      run: run
    } do
      expect(Pipeline, :run_platform_check, fn _task, %OsProcess{}, :ios, "xcodebuild test" ->
        {:ok, %{output: "ok\n", exit_code: 0}}
      end)

      assert {:ok, %{"content" => [%{"text" => "Exit status: 0\n\nok\n"}]}} =
               Mcp.call_run_tool(engineer, "run_platform_check", %{"platform" => "ios", "command" => "xcodebuild test"})

      assert [%{line: "[run] check ios: xcodebuild test"}] = Pipeline.list_run_events(run)
    end

    test "QA's device_connect reaches the device tool", %{qa: qa} do
      assert {:error, {:refused, said}} = Mcp.call_run_tool(qa, "device_connect", %{})
      assert said =~ "use browser_connect"
    end

    test "the engineer's mac_connect and mac_release reach the Mac tools", %{engineer: engineer} do
      reject(Tools, :grant_mac, 2)
      assert {:error, {:refused, said}} = Mcp.call_run_tool(engineer, "mac_connect", %{})
      assert said =~ "Say which `platform` you need the Mac for"

      expect(Tools, :release_mac, fn %OsProcess{} -> :ok end)

      assert {:ok, %{"content" => [%{"text" => "The Mac is released."}]}} =
               Mcp.call_run_tool(engineer, "mac_release", %{})
    end
  end
end
