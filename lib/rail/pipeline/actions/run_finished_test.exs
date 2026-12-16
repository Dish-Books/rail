defmodule Rail.Pipeline.Actions.RunFinishedTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  import Rail.Pipeline.Utils.FailPlanWithoutApp
  import Rail.Pipeline.Utils.QuestionQueue
  import Rail.Pipeline.Utils.WithTaskLock

  alias Rail.Git
  alias Rail.GitHub.Client
  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Pipeline.Workers.NotifyOwner
  alias Rail.Projects
  alias Rail.Projects.Schemas.Project
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.BrowserSession
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    roles =
      Map.new([:plan, :engineer, :qa, :review_lead, :demo], fn stage ->
        {:ok, role} = Roles.get_role(project_id: project.id, stage: stage)

        {stage, role}
      end)

    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Run Finished Issue"})

    {:ok, task} = Pipeline.create_task(issue, :plan)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    head = String.duplicate("a", 40)
    stub(Git, :get_or_create_checkout, fn _project, task -> {:ok, task.checkout_path} end)
    stub(Git, :branch_fingerprint, fn _path -> %{head_sha: head, dirty_digest: "clean"} end)
    stub(Git, :branch_unpushed?, fn _path -> false end)
    stub(Git, :checkout_dirty?, fn _path -> false end)
    stub(Git, :base_status, fn _path, "main" -> %{behind: false, conflicts: []} end)

    stub(Git, :read_default_branch_file, fn _project, path ->
      {:error, "fatal: path '#{path}' does not exist in 'refs/remotes/origin/main'"}
    end)

    Repo.insert!(%Round{
      task_id: task.id,
      number: 1,
      plan: "## Implementation plan\n\nExtend the module.",
      ticket: %Round.Ticket{title: "Run Finished Issue", description: "Body."}
    })

    exited = fn stage, run_attrs ->
      {:ok, run} =
        Pipeline.create_run(
          Map.merge(
            %{
              task_id: task.id,
              role_id: roles[stage].id,
              status: :running,
              conversation_id: "sess_run_finished",
              started_at: DateTime.utc_now()
            },
            run_attrs
          )
        )

      {:ok, os_process} =
        %OsProcess{}
        |> OsProcess.changeset(%{
          run_id: run.id,
          task_id: run.task_id,
          stream_path: "/tmp/run_finished/#{run.id}.ndjson",
          status: :running,
          started_at: DateTime.utc_now()
        })
        |> Repo.insert()

      {run, os_process}
    end

    Req.Test.stub(Client, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/app/installations/" <> _id} ->
          Req.Test.json(conn, %{"token" => "ghs_token"})

        {"GET", _pulls} ->
          Req.Test.json(conn, [])

        {"POST", _pulls} ->
          conn
          |> Plug.Conn.put_status(201)
          |> Req.Test.json(%{"number" => 7, "html_url" => "https://github.com/org/repo/pull/7", "draft" => true})
      end
    end)

    %{project: project, task: task, worktree: worktree, head: head, roles: roles, exited: exited}
  end

  test "records the exit against the run, marks the process finished and tells whoever is watching the pipeline", %{
    task: %Task{id: task_id},
    exited: exited
  } do
    Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")
    {run, os_process} = exited.(:plan, %{})

    assert {:ok, %Run{status: :finished, exit_code: 0, completed_at: %DateTime{}}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})

    assert %OsProcess{status: :finished} = Repo.reload!(os_process)
    assert %Run{status: :finished} = Repo.reload!(run)
    assert_received {:pipeline_changed, ^task_id}
  end

  test "a custom stage's turn leaves the task at the stage, saved file or not, since only Approve moves it on", %{
    project: project,
    task: task
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :custom, custom_stage: "License check"})
    {:ok, role} = Roles.get_custom_stage_role(project.id, "License check")

    for _turn <- 1..2 do
      {:ok, run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: role.id,
          status: :running,
          conversation_id: "sess_custom_stage",
          started_at: DateTime.utc_now()
        })

      {:ok, os_process} =
        %OsProcess{}
        |> OsProcess.changeset(%{
          run_id: run.id,
          task_id: task.id,
          stream_path: "/tmp/run_finished/#{run.id}.ndjson",
          status: :running,
          started_at: DateTime.utc_now()
        })
        |> Repo.insert()

      assert {:ok, %Run{status: :finished, stage_outcome: :in_progress, error: nil}} =
               Pipeline.run_finished(os_process, %{exit_code: 0})

      assert %Task{stage: :custom, custom_stage: "License check"} = Repo.reload!(task)
      Repo.delete!(Repo.reload!(os_process))
      Repo.delete!(Repo.reload!(run))
    end
  end

  test "usage accumulates across the processes a run is carried by", %{exited: exited} do
    {run, os_process} = exited.(:plan, %{usage: %Run.Usage{input_tokens: 10, output_tokens: 5}})

    {:ok, _run} =
      Pipeline.run_finished(os_process, %{
        exit_code: 0,
        usage: %Run.Usage{input_tokens: 1, output_tokens: 2}
      })

    assert %Run{usage: %Run.Usage{input_tokens: 11, output_tokens: 7}} = Repo.reload!(run)
  end

  test "a non-zero exit records the error and concludes nothing", %{task: task, exited: exited} do
    {%Run{id: run_id}, %OsProcess{id: os_process_id} = os_process} = exited.(:plan, %{})

    assert {:ok, %Run{exit_code: 2, error: "Exited with code 2", stage_outcome: :in_progress}} =
             Pipeline.run_finished(os_process, %{exit_code: 2, error: "Exited with code 2"})

    assert %Task{stage: :plan} = Repo.reload!(task)
    assert_enqueued(worker: NotifyOwner, args: %{run_id: run_id, os_process_id: os_process_id})
  end

  test "a chat reply that fails on a run already done tells nobody", %{exited: exited} do
    {_run, os_process} = exited.(:plan, %{stage_outcome: :done})

    assert {:ok, %Run{error: "Exited with code 2", stage_outcome: :done}} =
             Pipeline.run_finished(os_process, %{exit_code: 2, error: "Exited with code 2"})

    refute_enqueued(worker: NotifyOwner)
  end

  test "a process whose run is gone has nothing to settle, with an outcome or without", %{
    task: %Task{id: task_id},
    exited: exited
  } do
    Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")
    {run, os_process} = exited.(:plan, %{})
    Repo.delete!(run)

    assert {:error, :invalid_state} = Pipeline.run_finished(os_process)
    assert {:error, :invalid_state} = Pipeline.run_finished(os_process, %{exit_code: 0})
    refute_received {:pipeline_changed, ^task_id}
  end

  test "a message queued while the run worked goes out once it is idle", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, _task} = Pipeline.update_task(task, %{checkout_path: worktree})
    {run, os_process} = exited.(:plan, %{pending_chat: "Please also add a test"})

    test_pid = self()

    expect(Tools, :start_os_process, fn spawned, argv ->
      send(test_pid, {:dispatched, argv})
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{}} = Pipeline.run_finished(os_process, %{exit_code: 0}, async: false)

    assert %Run{pending_chat: nil} = Repo.reload!(run)
    assert_received {:dispatched, argv}
    assert Enum.any?(argv, &(&1 =~ "Please also add a test"))
  end

  describe "a turn that ends on its account's usage limit" do
    setup %{task: task, worktree: worktree} do
      {:ok, task} = Pipeline.update_task(task, %{stage: :review, checkout_path: worktree})
      backend = Repo.insert!(%Backend{name: :claude, executable_path: "/usr/bin/true", status: :ready})
      resets_at = DateTime.utc_now() |> DateTime.shift(hour: 1) |> DateTime.truncate(:second)

      outcome = %{
        exit_code: 1,
        error: "claude reported success: You've hit your 5-hour limit",
        usage_limit: %{type: "five_hour", resets_at: resets_at}
      }

      %{task: task, backend: backend, resets_at: resets_at, outcome: outcome}
    end

    test "goes on in its conversation on another account, with the account used up until it resets", %{
      exited: exited,
      backend: backend,
      resets_at: resets_at,
      outcome: outcome
    } do
      {%Run{id: run_id} = run, os_process} = exited.(:qa, %{platform: :android})
      os_process = os_process |> OsProcess.changeset(%{backend_id: backend.id}) |> Repo.update!()
      test_pid = self()

      expect(Tools, :start_os_process, fn %Run{id: ^run_id} = spawned, argv ->
        send(test_pid, {:continued, argv})
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, %Run{}} = Pipeline.run_finished(os_process, outcome, async: false)

      assert_received {:continued, argv}
      assert ["--resume", "sess_run_finished"] == Enum.drop(argv, Enum.find_index(argv, &(&1 == "--resume")))
      assert Enum.any?(argv, &(&1 =~ "hit its usage limit" and &1 =~ "continue from where you stopped"))

      assert %Run{status: :running, error: nil, pending_chat: nil, stage_outcome: :in_progress} = Repo.reload!(run)
      assert %OsProcess{status: :finished} = Repo.reload!(os_process)

      assert %{used_up: [%{kind: :five_hour}], resets_at: ^resets_at} =
               Backend.calculate_standing(Repo.reload!(backend), "claude-opus-5-5")

      assert Enum.any?(
               Pipeline.list_run_events(run),
               &(&1.line =~ "[rail] The account this turn ran on hit its 5-hour limit")
             )

      refute_enqueued(worker: NotifyOwner)
    end

    test "sends a message typed while it worked along with the note that it goes on", %{
      exited: exited,
      outcome: outcome
    } do
      {_run, os_process} = exited.(:qa, %{pending_chat: "Also check the empty state"})
      test_pid = self()

      expect(Tools, :start_os_process, fn spawned, argv ->
        send(test_pid, {:continued, argv})
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, %Run{}} = Pipeline.run_finished(os_process, outcome, async: false)
      assert_received {:continued, argv}
      assert Enum.any?(argv, &(&1 =~ "continue from where you stopped" and &1 =~ "Also check the empty state"))
    end

    test "names a weekly limit, or one the CLI did not name, and closes no browser for a turn that has none", %{
      exited: exited,
      outcome: outcome
    } do
      expect(Tools, :start_os_process, 2, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

      for {stage, type, window} <- [{:review_lead, "seven_day", "weekly limit"}, {:plan, nil, "usage limit"}] do
        {run, os_process} = exited.(stage, %{})
        limited = put_in(outcome.usage_limit.type, type)

        assert {:ok, %Run{}} = Pipeline.run_finished(os_process, limited, async: false)
        assert Enum.any?(Pipeline.list_run_events(run), &(&1.line =~ "hit its #{window}"))
      end
    end

    test "with no conversation to go on with fails as any other error does", %{exited: exited, outcome: outcome} do
      {run, os_process} = exited.(:qa, %{conversation_id: nil})
      reject(Tools, :start_os_process, 2)

      assert {:ok, %Run{error: "claude reported success: You've hit your 5-hour limit"}} =
               Pipeline.run_finished(os_process, outcome, async: false)

      assert %Run{status: :finished} = Repo.reload!(run)
    end
  end

  describe "a turn that loses its sandbox" do
    setup %{task: task, worktree: worktree} do
      {:ok, task} = Pipeline.update_task(task, %{stage: :review, checkout_path: worktree})
      %{task: task, outcome: %{exit_code: -1, error: "Its pod was gone."}}
    end

    test "goes on in its conversation in a new sandbox, telling nobody", %{exited: exited, outcome: outcome} do
      {%Run{id: run_id} = run, os_process} = exited.(:qa, %{pending_chat: "Also check the empty state"})
      os_process = os_process |> Ecto.Changeset.change(ended_reason: :sandbox_lost) |> Repo.update!()
      test_pid = self()

      expect(Tools, :start_os_process, fn %Run{id: ^run_id} = spawned, argv ->
        send(test_pid, {:continued, argv})
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, %Run{}} = Pipeline.run_finished(os_process, outcome, async: false)

      assert_received {:continued, argv}
      assert ["--resume", "sess_run_finished"] == Enum.drop(argv, Enum.find_index(argv, &(&1 == "--resume")))

      assert Enum.any?(
               argv,
               &(&1 =~ "its sandbox was lost" and &1 =~ "continue from where you stopped" and
                   &1 =~ "Also check the empty state")
             )

      assert %Run{status: :running, error: nil, pending_chat: nil, stage_outcome: :in_progress} = Repo.reload!(run)
      assert %OsProcess{status: :finished} = Repo.reload!(os_process)

      assert Enum.any?(
               Pipeline.list_run_events(run),
               &(&1.line =~ "[rail] This turn lost its sandbox before it finished, so it goes on" and
                   &1.line =~ "Its pod was gone.")
             )

      refute_enqueued(worker: NotifyOwner)
    end

    test "lost again straight after it went on settles with why, for a person to pick up", %{
      exited: exited,
      outcome: outcome
    } do
      {run, earlier} = exited.(:qa, %{})
      earlier |> Ecto.Changeset.change(status: :finished, ended_reason: :sandbox_lost) |> Repo.update!()

      {:ok, os_process} =
        %OsProcess{}
        |> OsProcess.changeset(%{
          run_id: run.id,
          task_id: run.task_id,
          stream_path: "/tmp/run_finished/#{run.id}-2.ndjson",
          status: :running,
          ended_reason: :sandbox_lost,
          started_at: DateTime.utc_now()
        })
        |> Repo.insert()

      reject(Tools, :start_os_process, 2)

      assert {:ok, %Run{status: :finished, error: "This turn lost its sandbox twice in a row" <> rest}} =
               Pipeline.run_finished(os_process, outcome, async: false)

      assert rest =~ "Its pod was gone. Message it to go on when ready."
      assert_enqueued(worker: NotifyOwner, args: %{run_id: run.id})
    end

    test "with no conversation to go on with fails as any other error does", %{exited: exited, outcome: outcome} do
      {run, os_process} = exited.(:qa, %{conversation_id: nil})
      os_process = os_process |> Ecto.Changeset.change(ended_reason: :sandbox_lost) |> Repo.update!()
      reject(Tools, :start_os_process, 2)

      assert {:ok, %Run{status: :finished, error: "Its pod was gone."}} =
               Pipeline.run_finished(os_process, outcome, async: false)

      assert %Run{status: :finished} = Repo.reload!(run)
    end
  end

  test "a turn that has its say with a message queued tells nobody, since the message goes straight back", %{
    task: task,
    exited: exited
  } do
    {:ok, _task} = Pipeline.update_task(task, %{checkout_path: create_temp_git_repo()})
    {_run, os_process} = exited.(:plan, %{pending_chat: "Please also add a test"})

    expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

    assert {:ok, %Run{stage_outcome: :done}} = Pipeline.run_finished(os_process, %{exit_code: 0}, async: false)
    refute_enqueued(worker: NotifyOwner)
  end

  test "a run that came back clean latches done and moves nothing", %{task: task, exited: exited} do
    {%Run{id: run_id} = run, %OsProcess{id: os_process_id} = os_process} = exited.(:plan, %{})

    Pipeline.append_run_events(run.id, nil, ["The ticket is written."])

    assert {:ok, %Run{stage_outcome: :done}} = Pipeline.run_finished(os_process, %{exit_code: 0})

    assert %Task{stage: :plan} = Repo.reload!(task)

    assert [%Oban.Job{args: %{"run_id" => ^run_id, "os_process_id" => ^os_process_id}}] =
             all_enqueued(worker: NotifyOwner)
  end

  test "a turn someone stopped tells nobody, however it ended", %{exited: exited} do
    {_run, os_process} = exited.(:plan, %{})
    {:ok, os_process} = os_process |> Ecto.Changeset.change(ended_reason: :stopped) |> Repo.update()

    assert {:ok, %Run{stage_outcome: :done}} = Pipeline.run_finished(os_process, %{exit_code: 0})
    refute_enqueued(worker: NotifyOwner)
  end

  test "a run that already had its say is left alone however often it exits", %{task: task, exited: exited} do
    {run, os_process} = exited.(:plan, %{stage_outcome: :done})

    Pipeline.append_run_events(run.id, nil, ["Still done."])

    assert {:ok, %Run{stage_outcome: :done}} = Pipeline.run_finished(os_process, %{exit_code: 0})
    assert %Task{stage: :plan} = Repo.reload!(task)
    refute_enqueued(worker: NotifyOwner)
  end

  test "a run that asked something parks on it rather than concluding", %{task: task, exited: exited} do
    {run, os_process} = exited.(:plan, %{})
    {:ok, _asked} = Pipeline.ask_questions(run, [%{"prompt" => "Which database?"}])

    assert {:ok, %Run{stage_outcome: :in_progress}} = Pipeline.run_finished(os_process, %{exit_code: 0})

    assert [%{prompt: "Which database?"}] = pending_questions(task.id)
    assert_enqueued(worker: NotifyOwner, args: %{run_id: run.id})
  end

  test "a review agent turn that saved its review leaves the task at review with what it found", %{
    task: task,
    exited: exited
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :review})

    {:ok, _finding} =
      Pipeline.save_finding(task, %{
        key: "unhandled-nil",
        kind: :code,
        raised_by: :code_reviewer,
        title: "Nil is not handled",
        problem: "A task with no worktree crashes the page.",
        file: "lib/a.ex",
        line: 3,
        fix: "Guard the nil in the action.",
        why: "It crashes.",
        rule: "Every caller handles a missing worktree.",
        severity: :major,
        recommendation: :skip,
        places: [%{file: "lib/a.ex", line: 3, label: "handle/1"}],
        evidence: [%{name: "The clause", kind: :code, file: "lib/a.ex", line: 3}]
      })

    {:ok, _pass} = Pipeline.save_review(task)

    {_run, os_process} = exited.(:review_lead, %{})

    assert {:ok, %Run{stage_outcome: :done, error: nil}} = Pipeline.run_finished(os_process, %{exit_code: 0})
    assert %Task{stage: :review} = Repo.reload!(task)
    assert [%{key: "unhandled-nil", decision: nil}] = Pipeline.list_findings(task)
  end

  test "a QA turn that ends closes its own browser and leaves the others open", %{task: task, exited: exited} do
    {:ok, task} = Pipeline.update_task(task, %{stage: :review})

    for name <- ["qa", "demo"] do
      %BrowserSession{}
      |> BrowserSession.changeset(%{task_id: task.id, name: name, status: :running})
      |> Repo.insert!()
    end

    {_run, os_process} = exited.(:qa, %{})

    assert {:ok, %Run{}} = Pipeline.run_finished(os_process, %{exit_code: 1, error: "stopped"})

    assert [
             %BrowserSession{name: "demo", status: :running},
             %BrowserSession{name: "qa", status: :finished, ended_reason: :closed}
           ] = Repo.all(from s in BrowserSession, where: s.task_id == ^task.id, order_by: s.name)
  end

  test "a Plan turn that ends closes the browser it looked at the app in", %{task: task, exited: exited} do
    %BrowserSession{}
    |> BrowserSession.changeset(%{task_id: task.id, name: "plan", status: :running})
    |> Repo.insert!()

    {_run, os_process} = exited.(:plan, %{})

    assert {:ok, %Run{}} = Pipeline.run_finished(os_process, %{exit_code: 0})

    assert [%BrowserSession{name: "plan", status: :finished, ended_reason: :closed}] =
             Repo.all(from s in BrowserSession, where: s.task_id == ^task.id)
  end

  test "an engineer turn that ends closes the browser it retook screenshots in", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})

    %BrowserSession{}
    |> BrowserSession.changeset(%{task_id: task.id, name: "engineer", status: :running})
    |> Repo.insert!()

    {_run, os_process} = exited.(:engineer, %{})

    assert {:ok, %Run{}} = Pipeline.run_finished(os_process, %{exit_code: -1})

    assert [%BrowserSession{name: "engineer", status: :finished, ended_reason: :closed}] =
             Repo.all(from s in BrowserSession, where: s.task_id == ^task.id)
  end

  test "a QA turn that saved its report latches done and starts nothing while the other checks work", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :review, checkout_path: worktree})
    {:ok, _saved} = Pipeline.save_report(task, :qa, "Two rows.")
    {_run, os_process} = exited.(:qa, %{})
    reject(Tools, :start_os_process, 2)

    assert {:ok, %Run{stage_outcome: :done, error: nil}} = Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  test "a review agent turn that did not save its review says so and stays open", %{task: task, exited: exited} do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :review})
    {_run, os_process} = exited.(:review_lead, %{})

    assert {:ok, %Run{stage_outcome: :in_progress, error: "The review agent did not save its review."}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})

    assert %Task{stage: :review} = Repo.reload!(task)
  end

  test "a question another run left unanswered does not hold this run's finish", %{task: task, exited: exited} do
    {:ok, task} = Pipeline.update_task(task, %{stage: :review})
    {engineer_run, _engineer_process} = exited.(:engineer, %{})

    Repo.insert!(%Question{task_id: engineer_run.task_id, run_id: engineer_run.id, prompt: "Rebase onto main?"})

    {:ok, _finding} =
      Pipeline.save_finding(task, %{
        key: "unhandled-nil",
        kind: :code,
        raised_by: :code_reviewer,
        title: "Nil is not handled",
        problem: "A task with no worktree crashes the page.",
        file: "lib/a.ex",
        line: 3,
        fix: "Guard the nil in the action.",
        why: "It crashes.",
        rule: "Every caller handles a missing worktree.",
        severity: :major,
        recommendation: :skip,
        places: [%{file: "lib/a.ex", line: 3, label: "handle/1"}],
        evidence: [%{name: "The clause", kind: :code, file: "lib/a.ex", line: 3}]
      })

    {:ok, _pass} = Pipeline.save_review(task)

    {_run, os_process} = exited.(:review_lead, %{})

    assert {:ok, %Run{stage_outcome: :done}} = Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  test "a finish that blows up says so on the run", %{task: task, worktree: worktree, exited: exited} do
    {:ok, task} = Pipeline.update_task(task, %{stage: :review, checkout_path: worktree})
    {:ok, _pass} = Pipeline.save_review(task)
    stub(Git, :branch_fingerprint, fn _path -> raise "git fell over" end)

    {_run, os_process} = exited.(:review_lead, %{})

    assert {:ok, %Run{stage_outcome: :in_progress, error: "git fell over"}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  test "a run at a stage with no finish of its own records itself and moves nothing", %{
    task: task,
    exited: exited
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :review})
    {_run, os_process} = exited.(:demo, %{})

    assert {:ok, %Run{stage_outcome: :done}} = Pipeline.run_finished(os_process, %{exit_code: 0})
    assert %Task{stage: :review} = Repo.reload!(task)
  end

  test "an engineer turn stopped part way hands nothing over", %{task: task, worktree: worktree, exited: exited} do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {_run, os_process} = exited.(:engineer, %{})
    stub(Git, :branch_unpushed?, fn _path -> true end)

    reject(&Pipeline.hand_over_work/2)

    assert {:ok, %Run{stage_outcome: :in_progress, error: nil}} = Pipeline.run_finished(os_process, %{exit_code: -1})
  end

  test "an engineer turn that committed nothing new stays open for the turn that does", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {_run, os_process} = exited.(:engineer, %{})

    stub(Git, :branch_unpushed?, fn _path -> false end)
    reject(&Pipeline.hand_over_work/2)

    assert {:ok, %Run{stage_outcome: :in_progress, error: nil}} = Pipeline.run_finished(os_process, %{exit_code: 0})
    assert %Task{stage: :engineer} = Repo.reload!(task)
  end

  test "an engineer turn that committed hands its commits over and has its say", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {%Run{id: run_id}, os_process} = exited.(:engineer, %{})
    expect(Git, :branch_unpushed?, fn %{checkout_path: ^worktree} -> true end)

    expect(Pipeline, :hand_over_work, fn _scope, %Run{id: ^run_id} = run -> {:ok, run} end)

    assert {:ok, %Run{stage_outcome: :done, error: nil}} = Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  test "an engineer turn whose hand-over started CI is not done while CI runs", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {%Run{id: run_id}, os_process} = exited.(:engineer, %{})
    expect(Git, :branch_unpushed?, fn %{checkout_path: ^worktree} -> true end)

    expect(Pipeline, :hand_over_work, fn _scope, %Run{id: ^run_id} = run -> {:ok, %{run | status: :running}} end)

    assert {:ok, %Run{status: :running, stage_outcome: :in_progress}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  test "an engineer turn says what it left uncommitted", %{task: task, worktree: worktree, exited: exited} do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {run, os_process} = exited.(:engineer, %{})

    stub(Git, :checkout_dirty?, fn %{checkout_path: ^worktree} -> true end)

    assert {:ok, %Run{stage_outcome: :in_progress, error: nil}} = Pipeline.run_finished(os_process, %{exit_code: 0})

    assert [%{line: "[rail] This turn left uncommitted changes in the checkout." <> _rest}] =
             Pipeline.list_run_events(run)
  end

  test "an engineer run that already had its say does not hand over a second time", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {_run, os_process} = exited.(:engineer, %{stage_outcome: :done})
    stub(Git, :branch_unpushed?, fn _path -> true end)

    reject(&Pipeline.hand_over_work/2)

    assert {:ok, %Run{stage_outcome: :done, error: nil}} = Pipeline.run_finished(os_process, %{exit_code: 0})
    assert %Task{stage: :engineer} = Repo.reload!(task)
  end

  test "an engineer turn after the task left Engineer moves nothing, whatever it changed", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :review, checkout_path: worktree})
    {_run, os_process} = exited.(:engineer, %{stage_outcome: :done})
    stub(Git, :branch_unpushed?, fn _path -> true end)
    stub(Git, :checkout_dirty?, fn _path -> true end)

    reject(&Pipeline.hand_over_work/2)

    assert {:ok, %Run{stage_outcome: :done, error: nil}} = Pipeline.run_finished(os_process, %{exit_code: 0})
    assert %Task{stage: :review} = Repo.reload!(task)
  end

  test "a Plan run that left no plan, or no ticket, stays open for the message that fixes it", %{
    task: task,
    exited: exited
  } do
    Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [plan: nil])
    {_run, os_process} = exited.(:plan, %{})

    assert {:ok, %Run{stage_outcome: :in_progress, error: "The Plan agent did not save a plan."}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})

    assert %Task{stage: :plan} = Repo.reload!(task)

    Repo.delete_all(from(r in Round, where: r.task_id == ^task.id))
    {_run, os_process} = exited.(:plan, %{})

    assert {:ok, %Run{stage_outcome: :in_progress, error: "The Plan agent did not save a ticket."}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  test "a Plan run that left two options and no pick stays open for the message that fixes it", %{
    task: task,
    exited: exited
  } do
    put_design(task, [%{key: "a", title: "A"}, %{key: "b", title: "B"}])

    {_run, os_process} = exited.(:plan, %{})

    assert {:ok,
            %Run{
              stage_outcome: :in_progress,
              error: "The Plan agent saved 2 design options. It needs at least 3, or a pick."
            }} =
             Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  test "a Plan run that wrote its ticket, three complete options and its plan latches done", %{
    task: task,
    exited: exited
  } do
    put_design(task, [%{key: "a", title: "A"}, %{key: "b", title: "B"}, %{key: "c", title: "C"}])

    {_run, os_process} = exited.(:plan, %{})

    assert {:ok, %Run{stage_outcome: :done, error: nil}} = Pipeline.run_finished(os_process, %{exit_code: 0})
    assert %Task{stage: :plan} = Repo.reload!(task)
  end

  test "an outcome with string keys settles the same way, one with no exit code as a clean exit, and a usage record under a string key is taken as it is",
       %{exited: exited} do
    {_run, os_process} = exited.(:plan, %{})

    assert {:ok, %Run{exit_code: 3, error: "It went wrong"}} =
             Pipeline.run_finished(os_process, %{
               "exit_code" => 3,
               "error" => "It went wrong",
               "usage" => %{input_tokens: 4, output_tokens: 2}
             })

    {_run, os_process} = exited.(:plan, %{})

    assert {:ok, %Run{exit_code: 0, usage: %Run.Usage{input_tokens: 4}}} =
             Pipeline.run_finished(os_process, %{usage: %{input_tokens: 4}})

    {_run, os_process} = exited.(:plan, %{})

    assert {:ok, %Run{usage: %Run.Usage{output_tokens: 6}}} =
             Pipeline.run_finished(os_process, %{"exit_code" => 0, "usage" => %Run.Usage{output_tokens: 6}})
  end

  test "a clean exit that still recorded an error stays open", %{exited: exited} do
    {_run, os_process} = exited.(:plan, %{})

    assert {:ok, %Run{error: "It went wrong", stage_outcome: :in_progress}} =
             Pipeline.run_finished(os_process, %{exit_code: 0, error: "It went wrong"})
  end

  test "re-settling a process keeps what the run layer already wrote", %{exited: exited} do
    {_run, os_process} = exited.(:plan, %{exit_code: 1, error: "Recorded earlier"})

    assert {:ok, %Run{exit_code: 1, error: "Recorded earlier"}} = Pipeline.run_finished(os_process)
  end

  test "a run parked on a question stays parked when its process exits, and keeps the time it stopped to ask", %{
    exited: exited
  } do
    asked_at = DateTime.shift(DateTime.utc_now(), minute: -3)
    {_run, os_process} = exited.(:plan, %{status: :blocked_on_input, completed_at: asked_at})

    assert {:ok, %Run{status: :blocked_on_input, completed_at: ^asked_at}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  test "a run resumed after asking is dated from the turn that finished it", %{exited: exited} do
    asked_at = DateTime.shift(DateTime.utc_now(), minute: -3)
    {_run, os_process} = exited.(:plan, %{completed_at: asked_at})

    assert {:ok, %Run{status: :finished, completed_at: completed_at}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})

    assert DateTime.diff(completed_at, asked_at, :second) >= 180
  end

  test "a worktree setup that succeeded marks the worktree set up and enters the stage it held up", %{
    task: task,
    worktree: worktree,
    roles: roles,
    exited: exited
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {_run, os_process} = exited.(:engineer, %{})
    os_process = os_process |> OsProcess.changeset(%{kind: :setup}) |> Repo.update!()
    %{id: engineer_role_id} = roles[:engineer]

    expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

    assert {:ok, %Run{role_id: ^engineer_role_id, status: :running}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})

    assert %Task{setup_finished_at: %DateTime{}} = Repo.reload!(task)
  end

  test "a curator whose worktree needed setting up first starts once the setup finishes", %{
    project: project,
    task: task,
    worktree: worktree
  } do
    {:ok, curator} = Roles.get_role(project_id: project.id, stage: :curator)
    {:ok, task} = Pipeline.update_task(task, %{stage: :finalize, checkout_path: worktree})

    {:ok, %Run{id: run_id} = run} =
      Pipeline.create_run(%{task_id: task.id, role_id: curator.id, status: :running, started_at: DateTime.utc_now()})

    os_process =
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: task.id,
        kind: :setup,
        stream_path: "/tmp/run_finished/#{run.id}.ndjson",
        status: :running,
        started_at: DateTime.utc_now()
      })

    expect(Tools, :start_os_process, fn %Run{id: ^run_id} = spawned, ["-p", _prompt, "--model", _model | rest] ->
      assert "You are the curator agent." in rest
      {:ok, %OsProcess{run: %{spawned | status: :running}}}
    end)

    assert {:ok, %Run{id: ^run_id, status: :running}} = Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  test "a worktree setup that failed says so on the run and starts nothing", %{task: task, exited: exited} do
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer})
    {_run, os_process} = exited.(:engineer, %{})
    os_process = os_process |> OsProcess.changeset(%{kind: :setup}) |> Repo.update!()

    reject(Tools, :start_os_process, 2)

    assert {:ok, %Run{error: "The setup script failed (Exited with code 1)." <> _rest}} =
             Pipeline.run_finished(os_process, %{exit_code: 1, error: "Exited with code 1"})

    assert %Task{setup_finished_at: nil} = Repo.reload!(task)
  end

  test "a worktree set up under a conversation already going sends the message that was waiting", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {run, _agent_process} = exited.(:engineer, %{status: :finished, pending_chat: "Keep going"})

    setup_process =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: run.task_id,
        kind: :setup,
        stream_path: "/tmp/run_finished/#{run.id}.log",
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    test_pid = self()

    expect(Tools, :start_os_process, fn spawned, argv ->
      send(test_pid, {:dispatched, argv})
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{}} = Pipeline.run_finished(setup_process, %{exit_code: 0}, async: false)
    assert_received {:dispatched, argv}
    assert Enum.any?(argv, &(&1 =~ "Keep going"))
  end

  test "a message typed while a new worktree was set up waits for the stage's first turn", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {run, os_process} = exited.(:engineer, %{pending_chat: "Also check the logs"})
    os_process = os_process |> OsProcess.changeset(%{kind: :setup}) |> Repo.update!()

    expect(Tools, :start_os_process, fn spawned, argv ->
      refute Enum.any?(argv, &(&1 =~ "Also check the logs"))
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{status: :running}} = Pipeline.run_finished(os_process, %{exit_code: 0}, async: false)
    assert %Run{pending_chat: "Also check the logs"} = Repo.reload!(run)
  end

  test "a worktree set up for a stage the task has since left enters nothing", %{task: task, exited: exited} do
    {:ok, task} = Pipeline.update_task(task, %{stage: :review})
    {_run, os_process} = exited.(:engineer, %{})
    os_process = os_process |> OsProcess.changeset(%{kind: :setup}) |> Repo.update!()

    reject(Tools, :start_os_process, 2)

    assert {:ok, %Run{status: :finished, error: nil}} = Pipeline.run_finished(os_process, %{exit_code: 0})
    assert %Task{stage: :review, setup_finished_at: %DateTime{}} = Repo.reload!(task)
  end

  describe "a worktree setup on a project with a .env" do
    setup %{task: task, worktree: worktree} do
      stub(Tools, :get_sandbox_file, fn %Task{}, _path -> {:error, :missing} end)

      unique = System.unique_integer([:positive])

      {:ok, %Project{id: project_id} = project} =
        Projects.create_project(system_scope(), %{
          name: "Setup Env",
          github_repo: "example/setup-env-#{unique}",
          github_installation_id: 1,
          key: "senv#{unique}",
          default_branch: "main",
          setup_script: "scripts/setup.sh"
        })

      project |> Project.env_file_changeset("FOO=bar\n") |> Repo.update!()
      {:ok, task} = Pipeline.update_task(task, %{stage: :review, checkout_path: worktree})
      Repo.update_all(from(t in Task, where: t.id == ^task.id), set: [project_id: project_id])

      :ok
    end

    test "that succeeded leaves the project's lines in the checkout's .env", %{worktree: worktree, exited: exited} do
      {_run, os_process} = exited.(:engineer, %{})
      os_process = os_process |> OsProcess.changeset(%{kind: :setup}) |> Repo.update!()
      env = Path.join(worktree, ".env")
      test_pid = self()

      expect(Tools, :put_sandbox_files, fn %Task{}, files ->
        send(test_pid, {:written, Map.new(files, &{&1.path, &1.data})})
        :ok
      end)

      assert {:ok, %Run{status: :finished, error: nil}} = Pipeline.run_finished(os_process, %{exit_code: 0})
      assert_received {:written, %{^env => text}}
      assert text =~ "\nFOO=bar\n"
    end

    test "that failed leaves the checkout with no .env", %{exited: exited} do
      {_run, os_process} = exited.(:engineer, %{})
      os_process = os_process |> OsProcess.changeset(%{kind: :setup}) |> Repo.update!()
      reject(Tools, :put_sandbox_files, 2)

      assert {:ok, %Run{error: "The setup script failed" <> _rest}} =
               Pipeline.run_finished(os_process, %{exit_code: 1, error: "Exited with code 1"})
    end

    test "whose .env cannot be written fails, is not set up, and enters no stage", %{
      task: task,
      exited: exited
    } do
      {:ok, task} = Pipeline.update_task(task, %{stage: :engineer})
      stub(Tools, :put_sandbox_files, fn _task, _files -> {:error, "eisdir"} end)
      {%Run{id: setup_run_id}, os_process} = exited.(:engineer, %{})
      os_process = os_process |> OsProcess.changeset(%{kind: :setup}) |> Repo.update!()

      reject(Tools, :start_os_process, 2)

      assert {:ok, %Run{error: "Rail could not write the project's .env into the checkout (" <> _rest}} =
               Pipeline.run_finished(os_process, %{exit_code: 0})

      assert %Task{setup_finished_at: nil} = Repo.reload!(task)
      assert [%Run{id: ^setup_run_id}] = Repo.all(from(r in Run, where: r.task_id == ^task.id))
    end

    test "whose .env cannot be written keeps a message queued during it, and starts nothing", %{
      task: task,
      exited: exited
    } do
      {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer})
      stub(Tools, :put_sandbox_files, fn _task, _files -> {:error, "eisdir"} end)
      {run, os_process} = exited.(:engineer, %{pending_chat: "Also check the logs"})
      os_process = os_process |> OsProcess.changeset(%{kind: :setup}) |> Repo.update!()

      reject(Tools, :start_command_process, 4)
      reject(Tools, :start_os_process, 2)

      assert {:ok, %Run{error: "Rail could not write the project's .env into the checkout" <> _rest}} =
               Pipeline.run_finished(os_process, %{exit_code: 0}, async: false)

      assert %Run{pending_chat: "Also check the logs"} = Repo.reload!(run)
    end

    test "that failed keeps a message queued during it, and starts nothing", %{task: task, exited: exited} do
      {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer})
      {run, os_process} = exited.(:engineer, %{pending_chat: "Also check the logs"})
      os_process = os_process |> OsProcess.changeset(%{kind: :setup}) |> Repo.update!()

      reject(Tools, :start_command_process, 4)
      reject(Tools, :start_os_process, 2)

      assert {:ok, %Run{error: "The setup script failed" <> _rest}} =
               Pipeline.run_finished(os_process, %{exit_code: 1, error: "Exited with code 1"}, async: false)

      assert %Run{pending_chat: "Also check the logs"} = Repo.reload!(run)
      assert_enqueued(worker: NotifyOwner, args: %{run_id: run.id})
    end
  end

  test "a Plan turn that failed for want of its browser keeps that error over what it left unsaved", %{
    task: task,
    exited: exited
  } do
    Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [plan: nil])
    {run, os_process} = exited.(:plan, %{})
    _error = fail_plan_without_app(run, "Plan's browser could not start.")

    assert {:ok, %Run{error: "Plan's browser could not start. Plan designs from the running app" <> _rest}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  describe "a worktree setup beside Plan's agent" do
    setup %{task: task, worktree: worktree, exited: exited} do
      {:ok, task} = Pipeline.update_task(task, %{stage: :plan, checkout_path: worktree})
      {run, _agent} = exited.(:plan, %{})

      setup_process =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: task.id,
          kind: :setup,
          stream_path: "/tmp/run_finished/#{run.id}.log",
          status: :running,
          started_at: DateTime.utc_now()
        })

      reject(Tools, :start_os_process, 2)
      reject(Tools, :start_command_process, 4)

      %{task: task, run: run, setup_process: setup_process}
    end

    test "that succeeded marks the worktree set up, says so, and leaves the agent's run as it was", %{
      task: task,
      run: run,
      setup_process: setup_process
    } do
      assert {:ok, %Run{status: :running, error: nil, exit_code: nil}} =
               Pipeline.run_finished(setup_process, %{exit_code: 0}, async: false)

      assert %Task{stage: :plan, setup_finished_at: %DateTime{}} = Repo.reload!(task)
      assert %Run{status: :running, completed_at: nil, stage_outcome: :in_progress} = Repo.reload!(run)
      assert %OsProcess{status: :finished} = Repo.reload!(setup_process)
      assert Enum.any?(Pipeline.list_run_events(run), &(&1.line =~ "The checkout is set up"))
    end

    test "that failed fails the plan and is not set up", %{task: task, run: run, setup_process: setup_process} do
      assert {:ok, %Run{status: :running, error: "The setup script failed (Exited with code 1)" <> rest}} =
               Pipeline.run_finished(setup_process, %{exit_code: 1, error: "Exited with code 1"}, async: false)

      assert rest =~ "never from the code alone, so the plan failed"
      assert %Task{setup_finished_at: nil} = Repo.reload!(task)
      assert %Run{status: :running, error: "The setup script failed" <> _rest} = Repo.reload!(run)
    end

    test "that was stopped says so, after the agent's own turn ended", %{
      task: task,
      run: run,
      setup_process: setup_process
    } do
      {:ok, _finished} = Pipeline.update_run(run, %{status: :finished})

      assert {:ok, %Run{status: :finished}} = Pipeline.run_finished(setup_process, %{exit_code: -1}, async: false)
      assert %Task{setup_finished_at: nil} = Repo.reload!(task)
      assert Enum.any?(Pipeline.list_run_events(run), &(&1.line =~ "The setup was stopped"))
    end

    test "whose .env cannot be written is not set up, and fails the plan", %{
      task: task,
      run: run,
      setup_process: setup_process
    } do
      stub(Tools, :get_sandbox_file, fn _task, _path -> {:error, :missing} end)
      stub(Tools, :put_sandbox_files, fn _task, _files -> {:error, "eisdir"} end)
      unique = System.unique_integer([:positive])

      {:ok, %Project{id: project_id} = project} =
        Projects.create_project(system_scope(), %{
          name: "Setup Env Beside",
          github_repo: "example/setup-env-beside-#{unique}",
          github_installation_id: 1,
          key: "senvb#{unique}",
          default_branch: "main",
          setup_script: "scripts/setup.sh"
        })

      project |> Project.env_file_changeset("FOO=bar\n") |> Repo.update!()
      Repo.update_all(from(t in Task, where: t.id == ^task.id), set: [project_id: project_id])

      assert {:ok, %Run{status: :running, error: "Rail could not write the project's .env into the checkout" <> _rest}} =
               Pipeline.run_finished(setup_process, %{exit_code: 0}, async: false)

      assert %Task{setup_finished_at: nil} = Repo.reload!(task)
      assert %Run{error: "Rail could not write the project's .env" <> _rest} = Repo.reload!(run)
    end
  end

  test "an engineer's platform check settles nothing of its run, which its agent is still working in", %{
    exited: exited
  } do
    {run, os_process} = exited.(:engineer, %{})
    check = os_process |> OsProcess.changeset(%{kind: :check, platform: :ios}) |> Repo.update!()
    reject(Git, :push_branch, 3)

    assert {:ok, %Run{status: :running, stage_outcome: :in_progress}} = Pipeline.run_finished(check, %{exit_code: 65})
    assert %OsProcess{status: :finished} = Repo.reload!(check)
    assert %Run{status: :running} = Repo.reload!(run)
  end

  test "CI that passed pushes the branch and has the engineer's run done", %{task: task, exited: exited} do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer})
    {_run, os_process} = exited.(:engineer, %{ci_failure_streak: 2})
    %OsProcess{id: os_process_id} = os_process = os_process |> OsProcess.changeset(%{kind: :ci}) |> Repo.update!()

    expect(Git, :push_branch, fn _scope, _task, %OsProcess{id: ^os_process_id} -> :ok end)

    assert {:ok, %Run{stage_outcome: :done, ci_failure_streak: 0, error: nil}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  test "CI that ends after a newer CI on its platform started leaves the run to the newer one", %{
    task: task,
    exited: exited
  } do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer})
    {run, os_process} = exited.(:engineer, %{review_on_ci_pass: true})
    os_process = os_process |> OsProcess.changeset(%{kind: :ci}) |> Repo.update!()

    Repo.insert!(%OsProcess{
      run_id: run.id,
      task_id: task.id,
      kind: :ci,
      stream_path: "/tmp/run_finished/#{run.id}-newer.ndjson",
      status: :running,
      started_at: DateTime.utc_now()
    })

    reject(Git, :push_branch, 3)
    reject(Pipeline, :start_engineer_run, 1)

    assert {:ok, %Run{status: :running}} = Pipeline.run_finished(os_process, %{exit_code: 124})
    assert %OsProcess{status: :finished} = Repo.reload!(os_process)
    assert %Run{status: :running, review_on_ci_pass: true, ci_failure_streak: 0, error: nil} = Repo.reload!(run)

    assert "[rail] An earlier CI run ended after a newer one started" <> _rest =
             List.last(Pipeline.list_run_events(run)).line
  end

  test "CI that passes while Discard holds the task's lock pushes nothing once its run is gone", %{
    task: task,
    exited: exited
  } do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer})
    {%Run{id: run_id}, os_process} = exited.(:engineer, %{})
    os_process = os_process |> OsProcess.changeset(%{kind: :ci}) |> Repo.update!()

    reject(Git, :push_branch, 3)

    pending =
      with_task_lock(task.id, fn ->
        pending = Elixir.Task.async(fn -> Pipeline.run_finished(os_process, %{exit_code: 0}) end)
        refute Elixir.Task.yield(pending, 100)
        Repo.delete_all(from(r in Run, where: r.id == ^run_id))
        pending
      end)

    assert {:error, :invalid_state} = Elixir.Task.await(pending)
  end

  test "an engineer turn that ends while Discard holds the task's lock hands nothing over once its run is gone", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {%Run{id: run_id}, os_process} = exited.(:engineer, %{})
    stub(Git, :branch_unpushed?, fn _path -> true end)

    reject(&Pipeline.hand_over_work/2)

    pending =
      with_task_lock(task.id, fn ->
        pending = Elixir.Task.async(fn -> Pipeline.run_finished(os_process, %{exit_code: 0}) end)
        refute Elixir.Task.yield(pending, 100)
        Repo.delete_all(from(r in Run, where: r.id == ^run_id))
        pending
      end)

    assert {:error, :invalid_state} = Elixir.Task.await(pending)
  end

  test "CI that passed on a branch that will not push says so and is not done", %{task: task, exited: exited} do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer})
    {_run, os_process} = exited.(:engineer, %{review_on_ci_pass: true})
    os_process = os_process |> OsProcess.changeset(%{kind: :ci}) |> Repo.update!()

    expect(Git, :push_branch, fn _scope, _task, _ci -> {:error, "remote rejected"} end)

    assert {:ok,
            %Run{
              stage_outcome: :in_progress,
              review_on_ci_pass: false,
              error: "CI passed, but the branch could not be pushed: remote rejected"
            }} =
             Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  test "CI that failed goes back to the engineer with the end of its output", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {run, os_process} = exited.(:engineer, %{review_on_ci_pass: true})
    os_process = os_process |> OsProcess.changeset(%{kind: :ci, command: "mise run ci"}) |> Repo.update!()
    _logged = Pipeline.append_run_events(run.id, nil, ["the engineer's turn"])
    _logged = Pipeline.append_run_events(run.id, os_process.id, Enum.map(1..200, &"line #{&1}"))
    _logged = Pipeline.append_run_events(run.id, os_process.id, ["\e[31m1 test, 1 failure\e[0m"])

    test_pid = self()

    expect(Tools, :start_os_process, fn spawned, argv ->
      send(test_pid, {:resumed, Enum.join(argv, " ")})
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{status: :running, ci_failure_streak: 1, review_on_ci_pass: false}} =
             Pipeline.run_finished(os_process, %{exit_code: 1, error: "Exited with code 1"})

    assert_received {:resumed, prompt}
    assert prompt =~ "`mise run ci` exited with code 1"
    assert prompt =~ "1 test, 1 failure"
    assert prompt =~ "line 60"
    refute prompt =~ "line 50\n"
    refute prompt =~ "the engineer's turn"
    refute prompt =~ "failing tests"
    assert prompt =~ "`#{os_process.stream_path}`"
    assert prompt =~ "Fix what it reports and commit the fix."
    assert prompt =~ "A failure your change did not cause is still yours to clear"
    assert prompt =~ "merge it in when it has the fix, and otherwise fix the failing test or code here"
    assert prompt =~ "Never end the turn with nothing changed"

    assert %{line: "[rail] CI failed, so its output went back to the engineer (1 of 3)."} =
             List.last(Pipeline.list_run_events(run))
  end

  test "CI that failed resumes the engineer on the prompt merged to the project's .rail/prompts", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    stub(Git, :read_default_branch_file, fn _project, path ->
      if path == ".rail/prompts/engineer.md",
        do: {:ok, "From the repo.\n"},
        else: {:error, "fatal: path '#{path}' does not exist in 'refs/remotes/origin/main'"}
    end)

    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {_run, os_process} = exited.(:engineer, %{})
    os_process = os_process |> OsProcess.changeset(%{kind: :ci, command: "mise run ci"}) |> Repo.update!()

    expect(Tools, :start_os_process, fn spawned, argv ->
      assert ["--append-system-prompt", "From the repo."] in Enum.chunk_every(argv, 2, 1)
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{status: :running}} = Pipeline.run_finished(os_process, %{exit_code: 1})
  end

  test "CI that timed out goes back to the engineer saying so", %{task: task, worktree: worktree, exited: exited} do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {_run, os_process} = exited.(:engineer, %{})

    os_process =
      os_process
      |> OsProcess.changeset(%{kind: :ci, command: "mise run ci"})
      |> Repo.update!()

    expect(Tools, :start_os_process, fn spawned, argv ->
      assert Enum.any?(argv, &(&1 =~ "`mise run ci` timed out and was stopped"))
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{status: :running}} = Pipeline.run_finished(os_process, %{exit_code: 124})
  end

  test "CI that failed a third time in a row waits for a person", %{task: task, exited: exited} do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer})
    {_run, os_process} = exited.(:engineer, %{ci_failure_streak: 2, review_on_ci_pass: true})
    os_process = os_process |> OsProcess.changeset(%{kind: :ci}) |> Repo.update!()

    reject(Tools, :start_os_process, 2)

    assert {:ok,
            %Run{
              status: :finished,
              ci_failure_streak: 3,
              review_on_ci_pass: false,
              error: "CI failed 3 times in a row" <> _rest
            }} =
             Pipeline.run_finished(os_process, %{exit_code: 1})
  end

  test "CI that was stopped before it finished sends nothing back", %{task: task, exited: exited} do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer})
    {_run, os_process} = exited.(:engineer, %{ci_failure_streak: 1, review_on_ci_pass: true})
    os_process = os_process |> OsProcess.changeset(%{kind: :ci}) |> Repo.update!()

    reject(Tools, :start_os_process, 2)

    assert {:ok,
            %Run{ci_failure_streak: 1, review_on_ci_pass: false, error: "CI was stopped before it finished." <> _rest}} =
             Pipeline.run_finished(os_process, %{exit_code: -1})
  end

  test "CI that failed with dispatch off says the engineer was not resumed", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {_run, os_process} = exited.(:engineer, %{})
    os_process = os_process |> OsProcess.changeset(%{kind: :ci, command: "mise run ci"}) |> Repo.update!()

    expect(Tools, :start_os_process, fn _spawned, _argv -> {:error, :dispatch_disabled} end)

    assert {:ok, %Run{status: :finished, error: "Dispatch is off, so the engineer was not resumed."}} =
             Pipeline.run_finished(os_process, %{exit_code: 1})
  end

  test "CI that failed and could not resume the engineer keeps why", %{task: task, worktree: worktree, exited: exited} do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {run, os_process} = exited.(:engineer, %{})
    os_process = os_process |> OsProcess.changeset(%{kind: :ci, command: "mise run ci"}) |> Repo.update!()

    expect(Tools, :start_os_process, fn spawned, _argv ->
      {:ok, failed} = Pipeline.update_run(spawned, %{status: :failed, error: "Failed to spawn runner: :enoent"})
      {:error, {:spawn_failed, :enoent, failed}}
    end)

    assert {:ok, %Run{error: "Failed to spawn runner: :enoent"}} = Pipeline.run_finished(os_process, %{exit_code: 1})
    assert %Run{ci_failure_streak: 1} = Repo.reload!(run)
  end

  test "CI that passed on a branch GitHub will not give a token for says why", %{task: task, exited: exited} do
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer})
    {_run, os_process} = exited.(:engineer, %{})
    os_process = os_process |> OsProcess.changeset(%{kind: :ci}) |> Repo.update!()

    expect(Git, :push_branch, fn _scope, _task, _ci -> {:error, {:github_api_error, 401, %{}}} end)

    assert {:ok, %Run{error: "CI passed, but the branch could not be pushed: {:github_api_error, 401, %{}}"}} =
             Pipeline.run_finished(os_process, %{exit_code: 0})
  end

  describe "CI that passed on a commit" do
    setup %{project: project, task: task, worktree: worktree, head: head} do
      {:ok, _project} = Projects.update_project(system_scope(), project, %{ci_command: "mise run ci"})
      {:ok, task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
      expect(Git, :push_branch, fn _scope, %Task{checkout_path: ^worktree}, _ci -> :ok end)

      %{task: task, ci: %{kind: :ci, exit_code: 0, head_sha: head}}
    end

    test "a human asked for goes on to review with nobody clicking", %{task: task, exited: exited, ci: ci} do
      {_run, os_process} = exited.(:engineer, %{review_on_ci_pass: true})
      os_process = os_process |> OsProcess.changeset(ci) |> Repo.update!()
      test_pid = self()

      expect(Tools, :start_os_process, 2, fn spawned, _argv ->
        send(test_pid, {:spawned, Repo.preload(spawned, :role, force: true).role.stage})
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, %Run{stage_outcome: :done, review_on_ci_pass: false}} =
               Pipeline.run_finished(os_process, %{exit_code: 0})

      assert %Task{stage: :review} = Repo.reload!(task)
      assert_received {:spawned, :qa}
      assert_received {:spawned, :review}
    end

    test "nobody asked to review stays in engineer", %{task: task, exited: exited, ci: ci} do
      {_run, os_process} = exited.(:engineer, %{})
      os_process = os_process |> OsProcess.changeset(ci) |> Repo.update!()

      reject(Tools, :start_os_process, 2)

      assert {:ok, %Run{stage_outcome: :done}} = Pipeline.run_finished(os_process, %{exit_code: 0})
      assert %Task{stage: :engineer} = Repo.reload!(task)
    end

    test "a human asked for, with a commit made since CI ran, stays in engineer and says why", %{
      task: task,
      exited: exited,
      ci: ci
    } do
      {run, os_process} = exited.(:engineer, %{review_on_ci_pass: true})
      os_process = os_process |> OsProcess.changeset(ci) |> Repo.update!()
      stub(Git, :branch_fingerprint, fn _path -> %{head_sha: String.duplicate("b", 40), dirty_digest: "clean"} end)

      reject(Tools, :start_os_process, 2)

      assert {:ok, %Run{stage_outcome: :done, review_on_ci_pass: false}} =
               Pipeline.run_finished(os_process, %{exit_code: 0})

      assert %Task{stage: :engineer} = Repo.reload!(task)

      assert [%{line: "[rail] CI passed, but the work was not sent to review: " <> _reason}] =
               Pipeline.list_run_events(run)
    end

    test "a human asked for, with a message queued meanwhile, sends the engineer that, then review once answered", %{
      task: task,
      exited: exited,
      ci: ci
    } do
      {run, os_process} = exited.(:engineer, %{review_on_ci_pass: true, pending_chat: "Rename the filter too"})
      os_process = os_process |> OsProcess.changeset(ci) |> Repo.update!()
      test_pid = self()

      expect(Tools, :start_os_process, fn spawned, argv ->
        send(test_pid, {:dispatched, Enum.join(argv, " ")})
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, %Run{stage_outcome: :in_progress, review_on_ci_pass: true}} =
               Pipeline.run_finished(os_process, %{exit_code: 0}, async: false)

      assert %Task{stage: :engineer} = Repo.reload!(task)
      assert_received {:dispatched, prompt}
      assert prompt =~ "Rename the filter too"

      {:ok, answered} =
        %OsProcess{}
        |> OsProcess.changeset(%{
          run_id: run.id,
          task_id: run.task_id,
          stream_path: "/tmp/run_finished/#{run.id}-answer.ndjson",
          status: :running,
          started_at: DateTime.utc_now()
        })
        |> Repo.insert()

      expect(Tools, :start_os_process, 2, fn spawned, _argv ->
        send(test_pid, {:spawned, Repo.preload(spawned, :role, force: true).role.stage})
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, %Run{stage_outcome: :done}} = Pipeline.run_finished(answered, %{exit_code: 0})
      assert %Task{stage: :review} = Repo.reload!(task)
      assert_received {:spawned, :qa}
      assert_received {:spawned, :review}
    end
  end

  test "an engineer that committed and asks something parks on it rather than handing over", %{
    task: task,
    worktree: worktree,
    exited: exited
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer, checkout_path: worktree})
    {run, os_process} = exited.(:engineer, %{})
    stub(Git, :branch_unpushed?, fn _path -> true end)
    {:ok, _asked} = Pipeline.ask_questions(run, [%{"prompt" => "Keep both migrations?"}])

    reject(&Pipeline.hand_over_work/2)

    assert {:ok, %Run{}} = Pipeline.run_finished(os_process, %{exit_code: 0})
    assert [%{prompt: "Keep both migrations?"}] = pending_questions(task.id)
  end

  describe "a review agent an earlier round latched, then messaged" do
    setup %{task: task, worktree: worktree, roles: roles} do
      {:ok, task} = Pipeline.update_task(task, %{stage: :review, checkout_path: worktree})

      {:ok, %Run{id: run_id} = run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: roles[:review_lead].id,
          status: :finished,
          stage_outcome: :done,
          conversation_id: "sess_run_finished_latched",
          started_at: DateTime.utc_now()
        })

      test_pid = self()
      stub(Git, :branch_unpushed?, fn _path -> false end)

      stub(Tools, :start_os_process, fn %Run{id: ^run_id} = spawned, _argv ->
        os_process =
          %OsProcess{}
          |> OsProcess.changeset(%{
            run_id: run_id,
            task_id: spawned.task_id,
            stream_path: "/tmp/run_finished/#{run_id}.ndjson",
            status: :running,
            started_at: DateTime.utc_now()
          })
          |> Repo.insert!()

        send(test_pid, {:spawned, os_process})
        {:ok, os_process}
      end)

      %{task: task, run: run}
    end

    test "ends without saving its review and reads failed with that error", %{run: run} do
      {:ok, :sent, %Run{}} = Pipeline.send_message(system_scope(), run, "Are you sure about the nil?")
      assert_receive {:spawned, os_process}

      assert {:ok, %Run{stage_outcome: :in_progress, error: "The review agent did not save its review."} = failed} =
               Pipeline.run_finished(os_process, %{exit_code: 0})

      assert :failed = failed |> Repo.preload(:questions, force: true) |> Run.state()
    end

    test "asks a question after a saved round and reads blocked, stopped or not", %{task: task, run: run} do
      {:ok, _pass} = Pipeline.save_review(Repo.preload(task, :issue))
      {:ok, :sent, %Run{}} = Pipeline.send_message(system_scope(), run, "Are you sure about the nil?")
      assert_receive {:spawned, os_process}
      {:ok, _asked} = Pipeline.ask_questions(run, [%{"prompt" => "Keep the guard?"}])

      assert {:ok, %Run{} = asked} = Pipeline.run_finished(os_process, %{exit_code: 0})
      assert :blocked = asked |> Repo.preload(:questions, force: true) |> Run.state()

      {:ok, stopped, nil} = Pipeline.stop_run(system_scope(), asked)
      assert %Run{status: :finished} = stopped
      assert :blocked = stopped |> Repo.preload(:questions, force: true) |> Run.state()
    end
  end

  describe "a round Rail answered from past answers" do
    setup %{project: project} do
      earlier = learnings_task(project, "RFG-1")
      past = %Question{id: "qst_rfg_past", prompt: "Postgres or SQLite?", answer: "Postgres.", status: :answered}
      rule = learn_correction(earlier, past)

      Repo.update_all(from(l in Rail.Learnings.Schemas.Learning, where: l.id == ^rule.id),
        set: [embedding: Pgvector.new(vector([1.0])), embedding_model: "gemini-embedding-001"]
      )

      stub_vertex(%{"Which database" => vector([1.0, 0.1])})
      :ok
    end

    test "is sent at once and the run carries on without a person", %{task: task, exited: exited} do
      {run, os_process} = exited.(:plan, %{})
      {:ok, _asked} = Pipeline.ask_questions(run, [%{"prompt" => "Which database?"}])

      assert {:ok, %Run{}} = Pipeline.run_finished(os_process, %{exit_code: 0})

      assert [%Question{answered_by_rail: true, delivered_at: %DateTime{}}] =
               Repo.all(from q in Question, where: q.task_id == ^task.id)

      lines = run |> Pipeline.list_run_events() |> Enum.map(& &1.line)
      assert "[answered from past answers] You asked: Which database?" in lines

      assert Enum.any?(
               lines,
               &(&1 =~ ~s([answered from past answers] Answered by Rail from Rail's answer on RFG-1, ) and
                   String.ends_with?(&1, ": Postgres."))
             )

      refute Enum.any?(lines, &String.starts_with?(&1, "[human]"))
      refute Enum.any?(lines, &(&1 =~ "When asked"))
      refute_enqueued(worker: NotifyOwner)
    end

    test "waits while a person still has a question to answer", %{task: task, exited: exited} do
      {run, os_process} = exited.(:plan, %{})

      {:ok, _asked} =
        Pipeline.ask_questions(run, [%{"prompt" => "Which database?"}, %{"prompt" => "Ship behind a flag?"}])

      assert {:ok, %Run{}} = Pipeline.run_finished(os_process, %{exit_code: 0})

      assert %Run{status: :blocked_on_input} = Repo.reload!(run)

      assert [%Question{answered_by_rail: true, delivered_at: nil}, %Question{status: :pending}] =
               Repo.all(from q in Question, where: q.task_id == ^task.id, order_by: [asc: q.inserted_at, asc: q.id])

      assert_enqueued(worker: NotifyOwner, args: %{run_id: run.id})
    end

    test "waits on a turn a person stopped, rather than resuming it", %{task: task, exited: exited} do
      {run, os_process} = exited.(:plan, %{})
      {:ok, _asked} = Pipeline.ask_questions(run, [%{"prompt" => "Which database?"}])
      {:ok, os_process} = os_process |> Ecto.Changeset.change(ended_reason: :stopped) |> Repo.update()
      reject(&Tools.start_os_process/2)

      assert {:ok, %Run{}} = Pipeline.run_finished(os_process, %{exit_code: 0})

      assert [%Question{answered_by_rail: true, delivered_at: nil}] =
               Repo.all(from q in Question, where: q.task_id == ^task.id)
    end
  end
end
