defmodule RailWeb.Mcp.Tools.GetPlanTest do
  use Rail.DataCase, async: true

  import RailWeb.Utils.McpErrorResponse

  alias Anubis.Server.Component.Tool
  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Rail.Git
  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users

  @plan String.trim("""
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
        """)

  @fix_plan "Guard nil.\n\n### What changes\n\n#### `nil-crash`\n\nGuard it at the caller.\n\n" <>
              "### File-level changes\n\n#### `lib/a.ex`\n\nGuards nil. For `nil-crash`.\n\n```elixir sketch\ndef go, do: :ok\n```"

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :get_or_create_checkout, fn _project, task -> {:ok, task.checkout_path} end)
    stub(Git, :branch_fingerprint, fn _checkout_path -> %{head_sha: String.duplicate("a", 40), dirty_digest: "clean"} end)
    stub(Git, :base_status, fn _checkout_path, _base -> %{behind: false, conflicts: []} end)
    stub(Git, :remove_task_checkout, fn _project, _task -> :ok end)
    n = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{github_id: "gh_gp_#{n}", login: "gp-#{n}", email: "gp-#{n}@example.com"})

    {:ok, user} = Users.update_user(system_scope(), user, %{tech_lead: true, project_ids: [project.id]})

    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Plan me", owner_user_id: user.id})

    {:ok, task} = Pipeline.create_task(issue, :plan)
    checkout_path = Path.join(System.tmp_dir!(), "rail_gp_wt_#{n}")
    Enum.each([checkout_path, checkout_path <> ".git"], &File.mkdir_p!/1)
    on_exit(fn -> File.rm_rf(checkout_path) end)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: checkout_path, pr_url: "https://github.com/ex/gp/pull/7"})
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    put_design(task, [%{key: "tabs", title: "Tabs"}], picked: "tabs")

    {:ok, _saved} =
      Pipeline.save_plan(task, %{
        title: "Plan me",
        description: "Read the plan.",
        priority: :high,
        estimate: 2,
        plan: @plan,
        design: "tabs",
        record_demo: true
      })

    {:ok, plan_role} = Roles.get_role(project_id: project.id, stage: :plan)

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: plan_role.id,
        status: :finished,
        stage_outcome: :done,
        conversation_id: "sess_gp_#{n}",
        started_at: DateTime.utc_now()
      })

    %{project: project, user: user, issue: issue, task: task, run: run, scope: Rail.Scope.for_user(user)}
  end

  test "a ticket's identifier, its task's id and its link each answer with that task and its rounds, newest first", %{
    user: %{login: login},
    issue: %{identifier: identifier},
    task: %{id: task_id, branch_name: branch} = task,
    run: run,
    scope: scope
  } do
    {:ok, _sent} = Pipeline.send_plan_to_lead(scope, run)
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer})
    {:ok, _approved} = Pipeline.approve_plan(scope, run)
    {:ok, round} = Pipeline.create_round(task)
    {:ok, _saved} = Pipeline.save_round_plan(round, %{"plan" => "Fix the nil."})
    url = RailWeb.Endpoint.url() <> "/tasks/#{task_id}?item=plan"
    plan = @plan

    assert {:ok,
            %{
              "identifier" => ^identifier,
              "task" => %{
                "id" => ^task_id,
                "url" => ^url,
                "stage" => "Implement",
                "branch" => ^branch,
                "pull_request" => "https://github.com/ex/gp/pull/7",
                "cleaned_up_at" => nil
              },
              "other_tasks" => [],
              "fix_plan" => nil,
              "rounds" => [
                %{
                  "number" => 2,
                  "plan" => "Fix the nil.",
                  "plan_version" => 1,
                  "plan_saved_at" => <<_saved_at::binary>>,
                  "ticket" => %{"title" => "Plan me"},
                  "record_demo" => false,
                  "ready_at" => nil,
                  "ready_by" => nil,
                  "approved_at" => nil,
                  "approved_by" => nil,
                  "design" => %{"key" => "tabs", "title" => "Tabs"}
                },
                %{
                  "number" => 1,
                  "plan" => ^plan,
                  "plan_version" => 1,
                  "plan_saved_at" => <<_first_saved_at::binary>>,
                  "ticket" => %{
                    "title" => "Plan me",
                    "description" => "Read the plan.",
                    "priority" => "high",
                    "estimate" => 2
                  },
                  "record_demo" => true,
                  "ready_at" => <<_ready_at::binary>>,
                  "ready_by" => ^login,
                  "approved_at" => <<_approved_at::binary>>,
                  "approved_by" => ^login,
                  "design" => %{"key" => "tabs", "title" => "Tabs"}
                }
              ]
            } = answer} = call_mcp_tool(scope, "get_plan", %{"identifier" => identifier})

    assert {:ok, ^answer} = call_mcp_tool(scope, "get_plan", %{"identifier" => task_id})
    assert {:ok, ^answer} = call_mcp_tool(scope, "get_plan", %{"identifier" => " #{url} "})
  end

  test "a plan Rail sent and approved by itself names Rail for both", %{
    issue: %{identifier: identifier},
    task: task,
    run: run,
    scope: scope
  } do
    {:ok, _sent} = Pipeline.send_plan_to_lead(system_scope(), run)
    {:ok, _moved} = Pipeline.update_task(task, %{stage: :engineer})
    {:ok, _approved} = Pipeline.approve_plan(system_scope(), run)

    assert {:ok, %{"rounds" => [%{"number" => 1, "ready_by" => "Rail", "approved_by" => "Rail"}]}} =
             call_mcp_tool(scope, "get_plan", %{"identifier" => identifier})
  end

  test "a round with only its ticket saved has no plan, and a plan being written reads as last saved", %{
    project: project,
    scope: scope
  } do
    {:ok, %{identifier: identifier} = issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Ticket only"})

    {:ok, task} = Pipeline.create_task(issue, :plan)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    {:ok, _saved} = Pipeline.save_plan(task, %{title: "Ticket only", description: "No plan yet."})

    assert {:ok,
            %{"rounds" => [%{"number" => 1, "plan" => nil, "plan_version" => 1, "ticket" => %{"title" => "Ticket only"}}]}} =
             call_mcp_tool(scope, "get_plan", %{"identifier" => identifier})

    {:ok, _saved} = Pipeline.save_plan(task, %{plan: @plan})
    plan = @plan

    assert {:ok, %{"rounds" => [%{"number" => 1, "plan" => ^plan, "plan_version" => 2, "ready_at" => nil}]}} =
             call_mcp_tool(scope, "get_plan", %{"identifier" => identifier})
  end

  test "a ticket started again reads its newer task and names the earlier, whose id still reads its own rounds", %{
    issue: %{identifier: identifier} = issue,
    task: %{id: earlier_id} = task,
    scope: scope
  } do
    {:ok, _cleaned} = Pipeline.cleanup_task(task)
    {:ok, %{id: newer_id} = newer} = Pipeline.create_task(issue, :plan)
    on_exit(fn -> File.rm_rf(newer.scratch_path) end)
    plan = @plan

    assert {:ok,
            %{"task" => %{"id" => ^newer_id, "cleaned_up_at" => nil}, "other_tasks" => [^earlier_id], "rounds" => []}} =
             call_mcp_tool(scope, "get_plan", %{"identifier" => identifier})

    assert {:ok,
            %{
              "identifier" => ^identifier,
              "task" => %{"id" => ^earlier_id, "cleaned_up_at" => <<_cleaned_at::binary>>},
              "other_tasks" => [^newer_id],
              "rounds" => [%{"number" => 1, "plan" => ^plan}]
            }} = call_mcp_tool(scope, "get_plan", %{"identifier" => earlier_id})
  end

  test "a split child's link reads the child's task, and the parent's own link reads the split", %{
    project: project,
    scope: scope
  } do
    {:ok, %{identifier: parent_identifier} = parent_issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Split me"})

    {:ok, %{id: parent_id}} = Pipeline.create_task(parent_issue, :split)

    {:ok, %{identifier: child_identifier} = child_issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Child", parent: parent_issue})

    {:ok, child} = Pipeline.create_task(child_issue, :engineer)
    %{id: child_id} = child |> Ecto.Changeset.change(parent_task_id: parent_id, split_position: 1) |> Repo.update!()
    on_exit(fn -> File.rm_rf(child.scratch_path) end)
    {:ok, _saved} = Pipeline.save_plan(child, %{title: "Child", description: "Its part.", plan: @plan})
    link = RailWeb.Endpoint.url() <> "/tasks/#{parent_id}?item=plan&child=#{child_identifier}"

    assert {:ok,
            %{
              "identifier" => ^child_identifier,
              "task" => %{"id" => ^child_id},
              "rounds" => [%{"number" => 1, "ticket" => %{"title" => "Child"}}]
            }} = call_mcp_tool(scope, "get_plan", %{"identifier" => link})

    assert {:ok,
            %{
              "identifier" => ^parent_identifier,
              "task" => %{"id" => ^parent_id, "stage" => "Split", "branch" => nil},
              "rounds" => []
            }} = call_mcp_tool(scope, "get_plan", %{"identifier" => "#{RailWeb.Endpoint.url()}/tasks/#{parent_id}"})
  end

  test "someone outside the project reads no such ticket or task, as for ones that do not exist", %{
    project: project,
    issue: %{identifier: identifier},
    task: %{id: task_id},
    scope: scope
  } do
    outsider = user_scope(project_ids: [])
    %Response{content: [%{"text" => no_ticket}]} = mcp_error_response({:issue_not_found, identifier})
    %Response{content: [%{"text" => no_task}]} = mcp_error_response({:task_not_found, task_id})

    assert {:error, ^no_ticket} = call_mcp_tool(outsider, "get_plan", %{"identifier" => identifier})
    assert {:error, ^no_task} = call_mcp_tool(outsider, "get_plan", %{"identifier" => task_id})

    assert {:error, ^no_task} =
             call_mcp_tool(outsider, "get_plan", %{
               "identifier" => RailWeb.Endpoint.url() <> "/tasks/#{task_id}?item=plan"
             })

    missing = "#{project.key}-999999999"
    %Response{content: [%{"text" => no_missing_ticket}]} = mcp_error_response({:issue_not_found, missing})
    assert {:error, ^no_missing_ticket} = call_mcp_tool(scope, "get_plan", %{"identifier" => missing})

    %Response{content: [%{"text" => no_made_up_task}]} = mcp_error_response({:task_not_found, "tsk_01madeup"})
    assert {:error, ^no_made_up_task} = call_mcp_tool(scope, "get_plan", %{"identifier" => "tsk_01madeup"})
  end

  test "a ticket in reach that was never started says it has no task", %{project: project, scope: scope} do
    {:ok, %{identifier: unstarted}} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Never started"})

    %Response{content: [%{"text" => said}]} = mcp_error_response({:not_started, unstarted})
    assert {:error, ^said} = call_mcp_tool(scope, "get_plan", %{"identifier" => unstarted})
  end

  test "Claude's tool list has get_plan, read-only and taking an identifier", %{scope: scope} do
    assert {:reply, %{"tools" => tools}, _frame} =
             RailWeb.Mcp.Server.handle_request(
               %{"method" => "tools/list", "params" => %{}},
               Frame.new(%{current_scope: scope})
             )

    assert %Tool{input_schema: %{"required" => ["identifier"]}, annotations: %{readOnlyHint: true}} =
             Enum.find(tools, &(&1.name == "get_plan"))
  end

  describe "a fix round" do
    setup %{project: project, task: task} do
      {:ok, task} = Pipeline.update_task(task, %{stage: :review})
      {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)

      {:ok, run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: lead.id,
          status: :finished,
          stage_outcome: :done,
          conversation_id: "sess_gp_review_#{task.id}",
          started_at: DateTime.utc_now()
        })

      {:ok, finding} =
        Pipeline.save_finding(task, %{
          key: "nil-crash",
          title: "Nil crashes the page",
          kind: :code,
          raised_by: :code_reviewer,
          problem: "It crashes.",
          file: "lib/a.ex",
          line: 3,
          fix: "Guard it.",
          why: "It crashes.",
          rule: "Every caller handles nil.",
          severity: :major,
          recommendation: :fix,
          places: [%{file: "lib/a.ex", line: 3}],
          evidence: [%{name: "range", kind: :code, file: "lib/a.ex", line: 3}]
        })

      {:ok, %{round: 1}} = Pipeline.save_review(task)
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), finding, :fix)
      expect(Tools, :start_os_process, fn %Run{} = spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      {:ok, _started} = Pipeline.start_fix_round(system_scope(), run)
      %{task: task, review_run: run}
    end

    test "the fix plan comes apart from the rounds while written and waiting, and once approved is only a round", %{
      issue: %{identifier: identifier},
      task: task,
      review_run: run,
      scope: scope
    } do
      assert {:ok, %{"fix_plan" => %{"review_round" => 1, "plan" => nil, "version" => 0}, "rounds" => [%{"number" => 1}]}} =
               call_mcp_tool(scope, "get_plan", %{"identifier" => identifier})

      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => @fix_plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      rounds = Pipeline.list_rounds(task)
      fix_plan = Pipeline.read_fix_plan(task)

      assert {:ok,
              %{
                "fix_plan" => %{
                  "review_round" => 1,
                  "plan" => @fix_plan,
                  "version" => 1,
                  "saved_at" => <<_saved_at::binary>>,
                  "record_demo" => false
                },
                "rounds" => [%{"number" => 1, "ready_at" => nil, "approved_at" => nil}]
              }} = call_mcp_tool(scope, "get_plan", %{"identifier" => identifier})

      assert ^rounds = Pipeline.list_rounds(task)
      assert ^fix_plan = Pipeline.read_fix_plan(task)

      {:ok, _approved} = Pipeline.approve_fix_plan(system_scope(), run, 1)

      assert {:ok,
              %{
                "fix_plan" => nil,
                "rounds" => [
                  %{"number" => 2, "plan" => @fix_plan, "plan_version" => 1, "approved_by" => "Rail"},
                  %{"number" => 1}
                ]
              }} = call_mcp_tool(scope, "get_plan", %{"identifier" => identifier})
    end

    test "an approval landing between reading the fix plan and the rounds shows the plan once, as the newest round", %{
      issue: %{identifier: identifier},
      task: task,
      review_run: run,
      scope: scope
    } do
      {:ok, _saved} = Pipeline.save_fix_plan(task, %{"plan" => @fix_plan})
      {:ok, _done} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      stub(Pipeline, :list_rounds, fn task -> call_original(Pipeline, :list_rounds, [task]) end)

      expect(Pipeline, :list_rounds, fn task ->
        {:ok, _approved} = Pipeline.approve_fix_plan(system_scope(), run, 1)
        call_original(Pipeline, :list_rounds, [task])
      end)

      assert {:ok, %{"fix_plan" => nil, "rounds" => [%{"number" => 2, "plan" => @fix_plan}, %{"number" => 1}]}} =
               call_mcp_tool(scope, "get_plan", %{"identifier" => identifier})
    end
  end
end
