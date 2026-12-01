defmodule Rail.Pipeline.Utils.DispatchMessageTest do
  use Rail.DataCase, async: true

  import Rail.Pipeline.Utils.DispatchMessage

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Issues.Schemas.IssueStage
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.RunEvent
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @moduletag :real_update_plan_branch

  setup %{project: project} do
    scope = system_scope()

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :plan)

    {:ok, issue} = Issues.create_issue(scope, project, %{title: "Issue", description: "Dispatch Message Issue"})
    {:ok, task} = Pipeline.create_task(issue, :plan)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    # Git is only ever asked through Rail.Git, so the worktree is a plain directory, on the commit whose sha is all a's
    # with nothing changed against main, and the repo has no prompts of its own.
    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{worktree_path: worktree})

    stub(Git, :branch_fingerprint, fn %{worktree_path: ^worktree} ->
      %{head_sha: String.duplicate("a", 40), dirty_digest: String.duplicate("0", 64)}
    end)

    stub(Git, :load_diff, fn _scope, %Task{worktree_path: ^worktree}, :branch -> {:ok, []} end)

    stub(Git, :read_default_branch_file, fn _project, path ->
      {:error, "fatal: path '#{path}' does not exist in 'refs/remotes/origin/main'"}
    end)

    {:ok, %Run{id: run_id} = run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        conversation_id: "sess_dispatch_message",
        pending_chat: "Please also add a test",
        started_at: DateTime.utc_now()
      })

    # Says which task's turn was readied, so a test can tell a turn that commits from one that does not, and
    # finds its branch behind, which the turn's prompt opens with.
    test_pid = self()

    stub(Rail.Pipeline.Utils.PrepareTurn, :prepare_turn, fn %Run{task_id: task_id} ->
      send(test_pid, {:prepared, task_id})
      "The branch is behind origin/main.\n\n"
    end)

    # Says which task's branch a Plan turn brought up to the default branch; Git.fast_forward_branch has its own tests.
    stub(Git, :fast_forward_branch, fn _project, %Task{id: task_id} ->
      send(test_pid, {:fast_forwarded, task_id})
      {:ok, :up_to_date}
    end)

    %{project: project, task: task, run: run, run_id: run_id}
  end

  test "the run going out is said on the pipeline topic, for lists that show it", %{run: %{task_id: task_id} = run} do
    expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
    Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")

    assert {:ok, %OsProcess{}} = dispatch_message(run, async: false)
    assert_received {:pipeline_changed, ^task_id}
  end

  test "sends the queued message to the one Plan agent, with no subagents and the stored prompt the repo has no file for, and takes it off the run",
       %{run: %{task_id: task_id} = run, run_id: run_id} do
    # Only a sandbox's checkout is moved up to the default branch.
    stub(Rail, :sandbox_runtime, fn -> :docker end)

    expect(Tools, :start_os_process, fn spawned, argv ->
      # A fix merged since the task started reaches the turn, and the setup that starts beside it.
      assert_received {:fast_forwarded, ^task_id}
      assert Enum.any?(argv, &(&1 =~ "Please also add a test"))
      refute Enum.any?(argv, &(&1 =~ "behind origin/main"))
      refute "--agents" in argv
      assert ["--append-system-prompt", "You are the plan agent."] in Enum.chunk_every(argv, 2, 1)
      {:ok, %OsProcess{run: spawned}}
    end)

    Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run_id}")

    assert {:ok, %OsProcess{}} = dispatch_message(run, async: false)
    assert %Run{pending_chat: nil, status: :running} = Repo.reload!(run)
    assert_received {:run_changed, ^run_id}
    # Plan never commits, so its turn needs neither a fresh default branch nor the owner's key.
    refute_received {:prepared, _task_id}
  end

  test "each turn carries the prompt merged to the project's .rail/prompts at the time", %{
    project: %{id: project_id},
    run: run
  } do
    # Read for each role the turn looks up, so every read finds it.
    stub(Git, :read_default_branch_file, fn %{id: ^project_id}, ".rail/prompts/plan.md" -> {:ok, "From the repo.\n"} end)

    expect(Tools, :start_os_process, fn spawned, argv ->
      assert ["--append-system-prompt", "From the repo."] in Enum.chunk_every(argv, 2, 1)
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = dispatch_message(run, async: false)
  end

  describe "a design picked while Plan was working" do
    setup %{task: task} do
      on_exit(fn -> File.rm_rf(task.scratch_path) end)
      dir = Path.join(task.scratch_path, "design")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "manifest.json"), ~s({"options": [{"key": "table", "title": "Table"}]}))
      File.write!(Path.join(dir, "picked"), "table")
      :ok
    end

    test "goes out ahead of the next message, and the conversation says so", %{run: run, run_id: run_id} do
      expect(Tools, :start_os_process, fn spawned, argv ->
        assert "I picked Table (table).\n\nPlease also add a test" in argv
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, %OsProcess{}} = dispatch_message(run, async: false)

      assert Repo.exists?(
               from e in RunEvent, where: e.run_id == ^run_id and e.line == "[rail] Sent with the pick: Table (table)."
             )
    end

    test "is not repeated once the plan is saved for it, or when the message is the pick itself", %{
      task: task,
      run: run
    } do
      {:ok, _picked} = Pipeline.update_run(run, %{pending_chat: "I picked Table (table)."})

      expect(Tools, :start_os_process, fn spawned, argv ->
        assert "I picked Table (table)." in argv
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, %OsProcess{}} = dispatch_message(run, async: false)

      plan =
        "## Implementation plan\n\n### Approach\n\nExtend it.\n\n### Decisions\n\n- Decision: one module changes.\n\n" <>
          "### Changes\n\n#### `lib/rail.ex`\n\nExtends it.\n\nWhy: it is where the change goes.\n\n```elixir sketch\ndef go, do: :ok\n```\n\n### Acceptance criteria\n\n- 1: `lib/rail.ex`\n\n" <>
          "### Verification\n\n- `lib/rail_test.exs`: covers it."

      {:ok, _saved} = Pipeline.save_plan(task, %{title: "A ticket", description: "Body.", plan: plan, design: "table"})
      {:ok, _queued} = Pipeline.update_run(Repo.reload!(run), %{status: :finished, pending_chat: "And a migration"})

      expect(Tools, :start_os_process, fn spawned, argv ->
        assert "And a migration" in argv
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, %OsProcess{}} = dispatch_message(run, async: false)
    end
  end

  # How the last turn ended is not how this one has ended, and a run left wearing
  # an error is a run nothing will ever latch as done.
  test "a person's message starts the count of CI failures sent back over, and the turn before takes its error with it",
       %{run: run} do
    {:ok, failed} =
      run |> Run.changeset(%{ci_failure_streak: 3, error: "Error: empty prompt", exit_code: 1}) |> Repo.update()

    expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

    assert {:ok, %OsProcess{}} = dispatch_message(failed, async: false)
    assert %Run{ci_failure_streak: 0, error: nil, exit_code: nil} = Repo.reload!(failed)
  end

  # The review agent commits nothing, so its turn readies no branch, and it leads nobody.
  test "a message to the review agent spawns it alone, with no subagents and no branch to bring up to date", %{
    project: project,
    task: %Task{id: task_id} = task
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :review})
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :review_lead)

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        conversation_id: "sess_dispatch_review_lead",
        pending_chat: "Check the empty state too",
        started_at: DateTime.utc_now()
      })

    expect(Tools, :start_os_process, fn spawned, argv ->
      refute "--agents" in argv
      assert "Check the empty state too" in argv

      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = dispatch_message(run, async: false)
    refute_received {:prepared, ^task_id}
  end

  # The engineer's turn starts on a fresh default branch, committing as the ticket's owner.
  test "a message to the engineer spawns it with no subagents, on a branch brought up to date", %{
    project: project,
    task: task
  } do
    {:ok, %Task{id: task_id} = task} = Pipeline.update_task(task, %{stage: :engineer})
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        conversation_id: "sess_dispatch_engineer",
        pending_chat: "Rename the button",
        started_at: DateTime.utc_now()
      })

    expect(Tools, :start_os_process, fn spawned, argv ->
      assert_received {:prepared, ^task_id}
      # The engineer's branch has its work on it, which Update merges the default branch into instead.
      refute_received {:fast_forwarded, ^task_id}
      assert "The branch is behind origin/main.\n\nRename the button" in argv
      refute "--agents" in argv
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = dispatch_message(run, async: false)
  end

  test "a message to a custom stage's agent resumes it with the issue's copy of its prompt, on no fresh branch", %{
    project: project,
    task: task
  } do
    stages = [%IssueStage{stage: :custom, name: "License check", prompt: "Check each license."}]

    Repo.preload(task, :issue).issue
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_embed(:stages, stages)
    |> Repo.update!()

    {:ok, %Task{id: task_id} = task} = Pipeline.update_task(task, %{stage: :custom, custom_stage: "License check"})
    {:ok, role} = Roles.get_custom_stage_role(project.id, "License check")

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        conversation_id: "sess_dispatch_custom",
        pending_chat: "Say which screens.",
        started_at: DateTime.utc_now()
      })

    expect(Tools, :start_os_process, fn spawned, argv ->
      refute_received {:prepared, ^task_id}
      assert "Say which screens." in argv
      assert "Check each license." in argv
      refute role.system_prompt in argv
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = dispatch_message(run, async: false)
  end

  test "a message that fails to spawn goes back on the run", %{run: run, run_id: run_id} do
    expect(Tools, :start_os_process, fn spawned, _argv -> {:error, {:spawn_failed, :enoent, spawned}} end)

    Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run_id}")

    assert {:error, {:spawn_failed, :enoent}} = dispatch_message(run, async: false)
    assert %Run{pending_chat: "Please also add a test"} = Repo.reload!(run)
    assert_received {:run_changed, ^run_id}
    assert [%RunEvent{line: "[rail] That message was not delivered: " <> _reason}] = Repo.all(RunEvent)
  end

  test "a message held back by disabled dispatch stays queued", %{run: run} do
    expect(Tools, :start_os_process, fn _spawned, _argv -> {:error, :dispatch_disabled} end)

    assert {:error, :dispatch_disabled} = dispatch_message(run, async: false)
    assert %Run{pending_chat: "Please also add a test"} = Repo.reload!(run)
  end

  # A worktree that cannot be made is the message never leaving, and the run has
  # to say so rather than look like it was delivered.
  test "a message with nowhere to run fails the run", %{run: run} do
    expect(Git, :get_or_create_worktree, fn _project, _task -> {:error, :no_such_branch} end)

    assert {:error, {:worktree_failed, :no_such_branch}} = dispatch_message(run, async: false)
    assert %Run{pending_chat: "Please also add a test"} = Repo.reload!(run)
    assert [%RunEvent{line: "[rail] That message was not delivered: " <> _reason}] = Repo.all(RunEvent)
  end

  test "a run that is gone has nothing to dispatch", %{run: run} do
    Repo.delete!(run)

    assert {:error, :invalid_state} = dispatch_message(run, async: false)
  end

  # Cleanup takes the worktree once the task merges, so the curator's conversation closes with the merge.
  test "a message to the curator after the task merged stays queued and spawns nothing", %{
    project: project,
    task: task
  } do
    {:ok, curator} = Roles.get_role(project_id: project.id, stage: :curator)

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: curator.id,
        status: :finished,
        stage_outcome: :done,
        conversation_id: "sess_curator",
        pending_chat: "Narrow the broadcast rule",
        started_at: DateTime.utc_now()
      })

    {:ok, _merged} = Pipeline.update_task(task, %{stage: :merged, merged_at: DateTime.utc_now()})
    reject(&Tools.start_os_process/2)

    assert {:error, :invalid_state} = dispatch_message(run, async: false)
    assert %Run{pending_chat: "Narrow the broadcast rule"} = Repo.reload!(run)
  end

  test "a message to the curator before the merge resumes it", %{project: project, task: task} do
    {:ok, curator} = Roles.get_role(project_id: project.id, stage: :curator)

    {:ok, %Run{id: run_id} = run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: curator.id,
        status: :finished,
        stage_outcome: :done,
        conversation_id: "sess_curator",
        pending_chat: "Narrow the broadcast rule",
        started_at: DateTime.utc_now()
      })

    expect(Tools, :start_os_process, fn %Run{id: ^run_id} = spawned, ["-p", "Narrow the broadcast rule" | _rest] ->
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = dispatch_message(run, async: false)
  end

  # Two dispatches can reach one queued message - the human sending it now and
  # the exit of the turn they interrupted - and the one that arrives second finds
  # the row empty. Spawning an agent with no prompt is an error the run then
  # wears, so the second one sends nothing at all.
  test "a queue someone else already emptied spawns nothing", %{run: run} do
    {:ok, drained} = run |> Run.changeset(%{pending_chat: nil}) |> Repo.update()

    reject(&Tools.start_os_process/2)

    assert {:error, :nothing_queued} = dispatch_message(drained, async: false)
  end

  describe "a worktree that still needs setting up" do
    setup %{project: project, task: task} do
      {:ok, _project} = Projects.update_project(system_scope(), project, %{worktree_setup_script: "bin/setup"})
      {:ok, engineer} = Roles.get_role(project_id: project.id, stage: :engineer)

      {:ok, engineer_run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: engineer.id,
          status: :finished,
          conversation_id: "sess_dispatch_engineer",
          pending_chat: "Please also add a test",
          started_at: DateTime.utc_now()
        })

      %{engineer_run: engineer_run}
    end

    test "gets that first, with the message left queued", %{engineer_run: run} do
      reject(Tools, :start_os_process, 2)

      expect(Tools, :start_command_process, fn spawned, :setup, "./bin/setup", _opts ->
        {:ok, %OsProcess{kind: :setup, run: spawned}}
      end)

      assert {:ok, %OsProcess{kind: :setup}} = dispatch_message(run, async: false)
      assert %Run{pending_chat: "Please also add a test", status: :running} = Repo.reload!(run)
    end

    test "with a setup that cannot start leaves the message queued and the run failed", %{engineer_run: run} do
      expect(Tools, :start_command_process, fn _run, :setup, _command, _opts -> {:error, :enoent} end)

      assert {:error, :worktree_setup_failed} = dispatch_message(run, async: false)
      assert %Run{pending_chat: "Please also add a test", status: :failed} = Repo.reload!(run)
    end

    # Plan reads and writes before it needs the app, so its turn goes out at once and the setup joins the line after.
    test "sends Plan's message at once and starts the setup beside it", %{run: %Run{id: run_id} = run} do
      test_pid = self()

      expect(Tools, :start_os_process, fn %Run{id: ^run_id} = spawned, _argv ->
        send(test_pid, :agent)
        {:ok, %OsProcess{kind: :agent, run: spawned}}
      end)

      expect(Tools, :start_command_process, fn %Run{id: ^run_id} = spawned, :setup, "./bin/setup", _opts ->
        assert_received :agent
        {:ok, %OsProcess{kind: :setup, run: spawned}}
      end)

      assert {:ok, %OsProcess{kind: :agent}} = dispatch_message(run, async: false)
      assert %Run{pending_chat: nil, status: :running} = Repo.reload!(run)
    end

    test "sends Plan's message without a second setup while one is already on its way", %{task: task, run: run} do
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: task.id,
        kind: :setup,
        stream_path: "/tmp/dispatch_message/#{run.id}.log",
        status: :waiting_for_resources,
        started_at: DateTime.utc_now()
      })

      expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{kind: :agent, run: spawned}} end)
      reject(Tools, :start_command_process, 4)

      assert {:ok, %OsProcess{kind: :agent}} = dispatch_message(run, async: false)
    end
  end

  describe "a message to a Review lead whose round waits on a person" do
    setup %{project: project, task: task} do
      {:ok, task} = Pipeline.update_task(task, %{stage: :review})
      {:ok, role} = Roles.get_role(project_id: project.id, stage: :review_lead)

      {:ok, %Run{id: lead_id} = lead} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: role.id,
          status: :finished,
          stage_outcome: :done,
          conversation_id: "sess_dispatch_latched_lead",
          pending_chat: "Are you sure about the nil?",
          started_at: DateTime.utc_now()
        })

      %{lead: lead, lead_id: lead_id}
    end

    test "puts the run back in progress, so the turn it starts is read on its own", %{lead: lead, lead_id: lead_id} do
      expect(Tools, :start_os_process, fn %Run{id: ^lead_id, stage_outcome: :in_progress} = spawned, _argv ->
        {:ok, %OsProcess{run: spawned}}
      end)

      assert {:ok, %OsProcess{}} = dispatch_message(lead, async: false)
      assert %Run{stage_outcome: :in_progress, status: :running} = Repo.reload!(lead)
    end

    test "whose worktree setup cannot start reads failed, not done", %{project: project, lead: lead} do
      {:ok, _project} = Projects.update_project(system_scope(), project, %{worktree_setup_script: "bin/setup"})

      expect(Tools, :start_command_process, fn _run, :setup, _command, _opts -> {:error, :enoent} end)

      assert {:error, :worktree_setup_failed} = dispatch_message(lead, async: false)
      assert :failed = lead |> Repo.reload!() |> Repo.preload(:questions) |> Run.state()
    end
  end

  test "a message to a done Plan run leaves it done", %{run: run} do
    {:ok, done} = Pipeline.update_run(run, %{stage_outcome: :done})
    expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

    assert {:ok, %OsProcess{}} = dispatch_message(done, async: false)
    assert %Run{stage_outcome: :done} = Repo.reload!(done)
  end
end
