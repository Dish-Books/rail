defmodule RailWeb.Mcp.Tools.StartTaskTest do
  use Rail.DataCase, async: true

  import Ecto.Query

  alias Anubis.Server.Component.Tool
  alias Anubis.Server.Frame
  alias Rail.Git
  alias Rail.GitHub.Client
  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Schemas.IssueStage
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Scope
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :branch_fingerprint, fn _checkout_path -> nil end)

    id = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{github_id: "mst_#{id}", login: "mst_#{id}", email: "mst_#{id}@example.com"})

    {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})

    insert = fn attrs ->
      %Issue{stages: attrs[:stages] || []}
      |> Issue.tracker_changeset(
        Map.merge(
          %{
            project_id: project.id,
            identifier: "#{project.key}-#{System.unique_integer([:positive])}",
            title: "Started from Claude",
            state: :todo
          },
          Map.delete(attrs, :stages)
        )
      )
      |> Repo.insert!()
    end

    %{user: user, scope: Scope.for_user(user), insert: insert}
  end

  test "a ticket with no task starts at Plan as the caller, who owns it now, and open pages hear of it", %{
    user: %{id: user_id, login: login},
    scope: scope,
    insert: insert
  } do
    %Issue{id: issue_id, identifier: identifier} = insert.(%{})
    Phoenix.PubSub.subscribe(Rail.PubSub, "issues")
    expect(Git, :get_or_create_checkout, fn _project, task -> {:ok, task.checkout_path} end)
    expect(Tools, :start_os_process, fn %Run{} = run, _argv -> {:ok, %OsProcess{task_id: run.task_id, run: run}} end)

    assert {:ok,
            %{
              "task" =>
                %{"identifier" => ^identifier, "stage" => "Plan", "assignee" => ^login, "waiting" => nil} = started
            }} = call_mcp_tool(scope, "start_task", %{"identifier" => String.downcase(identifier)})

    assert {:ok, %{"tasks" => [^started]}} = call_mcp_tool(scope, "list_tasks", %{"assignee" => "me"})
    assert %Issue{owner_user_id: ^user_id} = Repo.get!(Issue, issue_id)
    assert %Task{id: task_id, stage: :plan} = Repo.get_by(Task, issue_id: issue_id)
    assert [%Run{}] = Repo.all(from r in Run, where: r.task_id == ^task_id)
    assert_received {:issue_changed, ^issue_id}
  end

  test "a ticket whose workflow puts a custom stage first starts there", %{scope: scope, insert: insert} do
    stages = [
      %IssueStage{stage: :custom, name: "Missing strings", prompt: "List the keys with no translation."},
      %IssueStage{stage: :plan},
      %IssueStage{stage: :engineer}
    ]

    %Issue{id: issue_id, identifier: identifier} = insert.(%{stages: stages})
    stub(Git, :get_or_create_checkout, fn _project, task -> {:ok, task.checkout_path} end)
    expect(Tools, :start_os_process, fn %Run{} = run, _argv -> {:ok, %OsProcess{task_id: run.task_id, run: run}} end)

    assert {:ok, %{"task" => %{"identifier" => ^identifier, "stage" => "Missing strings"}}} =
             call_mcp_tool(scope, "start_task", %{"identifier" => identifier})

    assert %Task{stage: :custom, custom_stage: "Missing strings"} = Repo.get_by(Task, issue_id: issue_id)
  end

  test "a ticket with a linked pull request is adopted at Review, and one from a fork is refused", %{
    project: %{id: project_id} = project,
    scope: scope,
    insert: insert
  } do
    [adopted_number, fork_number] = for _pr <- 1..2, do: System.unique_integer([:positive])
    branch = "outside/claude-start-#{adopted_number}"
    url = "https://github.com/#{project.github_repo}/pull/#{adopted_number}"
    on_exit(fn -> File.rm_rf(Path.join([Rail.tasks_root(), project_id, branch])) end)

    %Issue{id: issue_id, identifier: identifier} =
      %{} |> insert.() |> Issue.pull_request_changeset(%{pr_number: adopted_number, pr_url: url}) |> Repo.update!()

    %Issue{identifier: fork_identifier} =
      %{} |> insert.() |> Issue.pull_request_changeset(%{pr_number: fork_number}) |> Repo.update!()

    pull_requests = %{
      "#{adopted_number}" => {branch, project.github_repo},
      "#{fork_number}" => {"patch-1", "someone/fork"}
    }

    Req.Test.stub(Client, fn conn ->
      case conn.request_path do
        "/app/installations/" <> _id ->
          Req.Test.json(conn, %{"token" => "ghs_token"})

        "/repos/" <> _repo_pulls_number ->
          number = Path.basename(conn.request_path)
          {ref, repo} = pull_requests[number]

          Req.Test.json(conn, %{
            "number" => String.to_integer(number),
            "state" => "open",
            "draft" => false,
            "html_url" => "https://github.com/#{project.github_repo}/pull/#{number}",
            "head" => %{"ref" => ref, "repo" => %{"full_name" => repo}},
            "base" => %{"ref" => "main"}
          })
      end
    end)

    stub(Git, :get_or_create_checkout, fn %{id: ^project_id}, %Task{branch_name: ^branch, checkout_path: path} ->
      Enum.each([path, path <> ".git"], &File.mkdir_p!/1)
      {:ok, path}
    end)

    stub(Git, :base_status, fn _path, "main" -> %{behind: false, conflicts: []} end)
    stub(Tools, :start_os_process, fn %Run{} = run, _argv -> {:ok, %OsProcess{task_id: run.task_id, run: run}} end)

    assert {:ok,
            %{"task" => %{"identifier" => ^identifier, "stage" => "Review", "branch" => ^branch, "pull_request" => ^url}}} =
             call_mcp_tool(scope, "start_task", %{"identifier" => identifier})

    assert %Task{stage: :review, pr_number: ^adopted_number} = Repo.get_by(Task, issue_id: issue_id)

    assert {:error, "That pull request comes from a fork, which Rail cannot push fixes to."} =
             call_mcp_tool(scope, "start_task", %{"identifier" => fork_identifier})
  end

  test "a ticket that has a task gets it back with its wait, twice, and nothing more starts", %{
    project: project,
    user: user,
    scope: scope,
    insert: insert
  } do
    reject(&Pipeline.start_task/2)
    reject(&Pipeline.adopt_pull_request/2)
    reject(&Tools.start_os_process/2)
    {:ok, plan} = Roles.get_role(project_id: project.id, stage: :plan)
    {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)

    %Issue{identifier: planned_identifier} =
      planned_issue = %{owner_user_id: user.id} |> insert.() |> Repo.preload(:project)

    {:ok, %Task{id: planned_id} = planned} = Pipeline.create_task(planned_issue, :plan)

    {:ok, %Run{id: planned_run_id, wait_started_at: planned_at}} =
      Pipeline.create_run(%{
        task_id: planned.id,
        role_id: plan.id,
        status: :finished,
        stage_outcome: :done,
        started_at: DateTime.utc_now()
      })

    %Issue{identifier: working_identifier} = working_issue = %{} |> insert.() |> Repo.preload(:project)
    {:ok, %Task{id: working_id} = working} = Pipeline.create_task(working_issue, :engineer)

    {:ok, _running} =
      Pipeline.create_run(%{task_id: working.id, role_id: engineer.id, status: :running, started_at: DateTime.utc_now()})

    planned_wait = "#{planned_run_id}:#{DateTime.to_unix(planned_at, :microsecond)}"
    task_ids = [planned_id, working_id]

    for _call <- 1..2 do
      assert {:ok,
              %{
                "task" => %{
                  "identifier" => ^planned_identifier,
                  "stage" => "Plan",
                  "waiting" => %{"id" => ^planned_wait, "kind" => "review", "summary" => "Review the plan"}
                }
              }} = call_mcp_tool(scope, "start_task", %{"identifier" => planned_identifier})

      assert {:ok, %{"task" => %{"identifier" => ^working_identifier, "stage" => "Implement", "waiting" => nil}}} =
               call_mcp_tool(scope, "start_task", %{"identifier" => working_identifier})
    end

    assert [_planned, _working] = Repo.all(from t in Task, where: t.issue_id in ^[planned_issue.id, working_issue.id])
    assert [_planned, _working] = Repo.all(from r in Run, where: r.task_id in ^task_ids)
  end

  test "a Done or Canceled ticket says so, and nothing starts", %{scope: scope, insert: insert} do
    reject(&Pipeline.start_task/2)

    for {state, label} <- [done: "Done", canceled: "Canceled"] do
      %Issue{id: issue_id, identifier: identifier} = insert.(%{state: state})
      message = "#{identifier} is #{label}, so no task starts on it."

      assert {:error, ^message} = call_mcp_tool(scope, "start_task", %{"identifier" => identifier})
      refute Repo.get_by(Task, issue_id: issue_id)
    end
  end

  test "a ticket in a project the caller can't open reads the same as one that does not exist", %{
    project: project,
    scope: scope,
    insert: insert
  } do
    reject(&Pipeline.start_task/2)
    key = "MST#{System.unique_integer([:positive])}"

    {:ok, hidden} =
      Projects.create_project(system_scope(), %{
        name: "Not granted",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main"
      })

    %Issue{id: hidden_id} = insert.(%{project_id: hidden.id, identifier: "#{key}-1"})

    for identifier <- ["#{key}-1", "#{project.key}-0"] do
      message = "No ticket #{identifier} in a project you can open. Use its identifier, such as RAIL-12."
      assert {:error, ^message} = call_mcp_tool(scope, "start_task", %{"identifier" => identifier})
    end

    refute Repo.get_by(Task, issue_id: hidden_id)
  end

  test "each refusal is the sentence the Issues page gives after did not start", %{
    scope: scope,
    insert: insert
  } do
    stub(Git, :get_or_create_checkout, fn _project, task -> {:ok, task.checkout_path} end)
    expect(Git, :get_or_create_checkout, fn _project, _task -> {:error, "no checkout"} end)
    expect(Tools, :start_os_process, fn _run, _argv -> {:error, :dispatch_disabled} end)

    for message <- [
          "Could not create the checkout: no checkout",
          "Dispatch is switched off, so no agent was started."
        ] do
      %Issue{identifier: identifier} = insert.(%{})
      assert {:error, ^message} = call_mcp_tool(scope, "start_task", %{"identifier" => identifier})
    end

    %Issue{id: issue_id, identifier: identifier} = insert.(%{})
    {:ok, _unlinked} = Users.unlink_github(scope)

    assert {:error, "Connect GitHub in Connected accounts before you start an issue."} =
             call_mcp_tool(scope, "start_task", %{"identifier" => identifier})

    refute Repo.get_by(Task, issue_id: issue_id)
  end

  test "a start keeps going after the call that began it is killed", %{scope: scope, insert: insert} do
    %Issue{id: issue_id, identifier: identifier} = insert.(%{})
    test_pid = self()

    stub(Git, :get_or_create_checkout, fn _project, task ->
      send(test_pid, {:git, self()})
      receive do: (:release -> {:ok, task.checkout_path})
    end)

    expect(Tools, :start_os_process, fn %Run{} = run, _argv -> {:ok, %OsProcess{task_id: run.task_id, run: run}} end)

    %{pid: call} =
      Elixir.Task.Supervisor.async_nolink(Rail.TaskSupervisor, fn ->
        call_mcp_tool(scope, "start_task", %{"identifier" => identifier})
      end)

    assert_receive {:git, git}
    called = Process.monitor(call)
    Process.exit(call, :kill)
    assert_receive {:DOWN, ^called, :process, _pid, :killed}

    starting = Process.monitor(git)
    send(git, :release)
    assert_receive {:DOWN, ^starting, :process, _pid, :normal}

    assert %Task{id: task_id, stage: :plan} = Repo.get_by(Task, issue_id: issue_id)
    assert [%Run{}] = Repo.all(from r in Run, where: r.task_id == ^task_id)
  end

  test "Claude's tool list has start_task, saying it starts the first stage or adopts the linked pull request", %{
    scope: scope
  } do
    assert {:reply, %{"tools" => tools}, _frame} =
             RailWeb.Mcp.Server.handle_request(
               %{"method" => "tools/list", "params" => %{}},
               Frame.new(%{current_scope: scope})
             )

    assert %Tool{description: description, input_schema: %{"required" => ["identifier"]}} =
             Enum.find(tools, &(&1.name == "start_task"))

    assert description =~ "at the ticket's first stage"
    assert description =~ "adopting its linked pull request"
  end
end
