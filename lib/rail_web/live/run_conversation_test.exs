defmodule RailWeb.Live.RunConversationTest do
  use RailWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users
  alias RailWeb.Live.RunConversation

  setup %{project: project} do
    # What is merged is read from the project's clone, which another test may have made, so reading it here
    # would spawn git: these pages see nothing on the default branch, as when there is no clone.
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :list_default_branch_paths, fn _project, paths -> if paths == [], do: MapSet.new() end)

    roles =
      Map.new([:plan, :engineer, :review_lead], fn stage ->
        {:ok, role} = Roles.get_role(project_id: project.id, stage: stage)
        {stage, role}
      end)

    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Conversation Issue"})
    {:ok, task} = Pipeline.create_task(issue, :plan)
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer})

    roles_map = Map.new(roles, fn {_stage, role} -> {role.id, role} end)

    # An account offering `model` that the conversation can name, its windows read as the
    # probe left them: `{label, percent left, resets_at}`.
    signed_in = fn model, windows, attrs ->
      {:ok, backend} =
        Tools.create_backend(system_scope(), %{
          name: :claude,
          label: attrs[:label],
          executable_path: "/usr/bin/true",
          models: [%{id: model}]
        })

      groups =
        Enum.map(windows, fn {label, left, resets_at} ->
          window = %{"label" => label, "remaining_percent" => left, "resets_at" => DateTime.to_iso8601(resets_at)}
          %{name: label, details: %{"windows" => [window]}}
        end)

      backend
      |> Backend.usage_changeset(%{name: :claude, status: attrs[:status] || :ready, usage: groups})
      |> Repo.update!()
    end

    %{project: project, task: task, roles: roles, roles_map: roles_map, signed_in: signed_in}
  end

  test "says so to a signed-in reader when the role on the tab has not run the task", %{task: task, roles_map: roles_map} do
    html =
      render_component(RunConversation,
        id: "conv",
        task: task,
        runs: [],
        roles_map: roles_map,
        current_scope: user_scope()
      )

    assert html =~ ~s(data-qa="conversation_empty_state")
    assert html =~ "This role has not run on the task yet."
  end

  test "names the role being read and describes its run", %{task: task, roles: roles, roles_map: roles_map} do
    {:ok, architect} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:plan].id,
        status: :finished,
        started_at: ~U[2026-09-09 09:00:00.000000Z],
        completed_at: ~U[2026-09-09 09:05:00.000000Z]
      })

    {:ok, engineer} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :running,
        conversation_id: "conv_engineer",
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    html =
      render_component(RunConversation,
        id: "conv",
        task: task,
        runs: [architect, engineer],
        roles_map: roles_map
      )

    # The most recent run is the one being read.
    assert html =~ ~s(id="conversation-role-#{engineer.role_id}")
    refute html =~ ~s(id="conversation-role-#{architect.role_id}")
    assert html =~ "running"
    assert html =~ "conversation conv_engineer"
  end

  test "renders each kind of thing said in the conversation", %{task: task, roles: roles, roles_map: roles_map} do
    {:ok, architect} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:plan].id,
        status: :finished,
        started_at: ~U[2026-09-09 09:00:00.000000Z]
      })

    {:ok, engineer} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :running,
        conversation_id: "conv_engineer",
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    Pipeline.append_run_events(
      engineer.id,
      nil,
      [
        "[human] Please implement the OAuth callback handler",
        "[run] Runner started execution",
        "I will start by reviewing the router.",
        "[tool read_file] lib/rail_web/router.ex",
        "[tool read_file] lib/rail_web/user_auth.ex",
        "Follow the schema plan closely.",
        "[rail] Automated check completed"
      ]
    )

    html =
      render_component(RunConversation,
        id: "conv",
        task: task,
        runs: [architect, engineer],
        roles_map: roles_map
      )

    assert html =~ ~s(data-qa="human-bubble")
    assert html =~ "Please implement the OAuth callback handler"
    assert html =~ ~s(data-qa="role-bubble")
    assert html =~ "I will start by reviewing the router."
    assert html =~ ~s(data-qa="activity-tile")
    assert html =~ "Tool activity (2 steps)"
    refute html =~ ~s(data-qa="activity-content")
    assert html =~ ~s(data-qa="rail-event")
    assert html =~ ~s(data-qa="system-event")
  end

  # Everyone on the task reads the same conversation, so "You" is only the reader.
  test "a person's message is theirs: You for the reader, their name for anyone else", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    id = System.unique_integer([:positive])

    {:ok, %{id: dana_id}} =
      Users.register_oauth_user(%{
        github_id: "gh_cnv_dana_#{id}",
        login: "dana-#{id}",
        name: "Dana Reyes",
        email: "d-#{id}@example.com"
      })

    {:ok, %{id: reader_id} = reader} =
      Users.register_oauth_user(%{
        github_id: "gh_cnv_reader_#{id}",
        login: "reader-#{id}",
        email: "r-#{id}@example.com"
      })

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        conversation_id: "conv_shared",
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    Pipeline.append_run_events(run.id, nil, [
      "[human] Written before senders were kept.",
      "[human:#{dana_id}] 3 comments on the diff",
      "[human:usr_gone] From someone since removed.",
      "[human:#{reader_id}] My own follow-up."
    ])

    html =
      render_component(RunConversation,
        id: "conv",
        task: task,
        runs: [run],
        roles_map: roles_map,
        current_scope: user_scope(user: reader)
      )

    assert ["You", "Dana Reyes", "Someone", "You"] =
             html
             |> Floki.parse_fragment!()
             |> Floki.find("[data-qa='human-bubble-sender']")
             |> Enum.map(&String.trim(Floki.text(&1)))
  end

  # What Rail sent on its own is a message to the agent like a person's, but it
  # says it was Rail and which reminder it was.
  test "a note Rail sent the agent by itself reads as Rail's, not as the human's", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :running,
        conversation_id: "conv_reminded",
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    Pipeline.append_run_events(run.id, nil, [
      "[rail] 1 finding had no evidence, so the report went back to QA (1 of 2).",
      "[reminder 1 of 2] This report is not valid yet.",
      "[reminder 1 of 2]",
      "[reminder 1 of 2] - Export button stays enabled (export-button-enabled): no evidence attached."
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert [bubble] = html |> Floki.parse_fragment!() |> Floki.find("[data-qa='reminder-bubble']")
    assert Floki.text(bubble) =~ ~r/Rail, automatically\s*· reminder 1 of 2/
    assert Floki.text(bubble) =~ "This report is not valid yet.\n\n- Export button stays enabled"
    refute html =~ ~s(data-qa="human-bubble")
  end

  test "a round Rail answered from past answers reads as Rail's, not as the viewer's", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :running,
        conversation_id: "conv_past_answers",
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    Pipeline.append_run_events(run.id, nil, [
      "[answered from past answers] You asked: Which database?",
      "[answered from past answers] Answered by Rail from Dana's answer on RAIL-65, Oct 3: Postgres."
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert [bubble] = html |> Floki.parse_fragment!() |> Floki.find("[data-qa='reminder-bubble']")
    assert Floki.text(bubble) =~ ~r/Rail, automatically\s*· answered from past answers/
    assert Floki.text(bubble) =~ "Answered by Rail from Dana's answer on RAIL-65, Oct 3: Postgres."
    refute html =~ ~s(data-qa="human-bubble")
  end

  describe "questions" do
    setup %{task: task, roles: roles} do
      {:ok, run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: roles[:engineer].id,
          status: :blocked_on_input,
          conversation_id: "conv_questions",
          started_at: ~U[2026-09-09 10:00:00.000000Z]
        })

      run = Repo.preload(run, task: :issue)

      first =
        Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?", options: ["Postgres"]})

      second = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which region?"})
      stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
      # Sending answers resumes the run, in a worktree the project has no clone to make.
      stub(Git, :get_or_create_worktree, fn _project, _task -> {:error, "There is no clone to make it from."} end)

      {:ok, reader} =
        Users.register_oauth_user(%{github_id: "gh_cnv_qst", login: "nell", name: "Nell", email: "n@example.com"})

      %{run: run, round: [first, second], scope: user_scope(user: reader)}
    end

    test "an open round takes the composer's place, even in a closed conversation, and without one the composer is back",
         %{task: task, roles_map: roles_map, run: run, round: round, scope: scope} do
      conversation = [
        round_questions: round,
        id: "conv",
        task: task,
        runs: [run],
        roles_map: roles_map,
        current_scope: scope
      ]

      open = render_component(RunConversation, conversation)
      assert open =~ ~s(data-qa="question-card")
      assert open =~ "Which database?"
      refute open =~ ~s(id="composer-root")

      closed = render_component(RunConversation, [closed: true] ++ conversation)
      assert closed =~ ~s(data-qa="question-card")
      refute closed =~ ~s(id="conversation-closed")

      none = render_component(RunConversation, Keyword.put(conversation, :round_questions, []))
      assert none =~ ~s(id="composer-root")
      refute none =~ ~s(data-qa="question-card")
    end

    test "a sent round reads as the sender's answers card, Rail's whole round as Rail's, and a typed message as a bubble",
         %{task: task, roles_map: roles_map, run: run, round: [first, second], scope: scope} do
      {:ok, _answered} = Pipeline.answer_question(scope, first, "Postgres")
      {:ok, _dismissed} = Pipeline.dismiss_question(second)
      {:ok, _sent, _run} = Pipeline.send_answers(scope, Repo.reload!(run))

      Pipeline.append_run_events(run.id, nil, [
        "[rail] ok",
        "[human:#{scope.user.id}] You asked: why group by file? Because the tray reads that way."
      ])

      blocked = run |> Repo.reload!() |> Repo.preload(task: :issue)
      third = Repo.insert!(%Question{task_id: blocked.task_id, run_id: blocked.id, prompt: "Behind a flag?"})

      {:ok, _by_rail} =
        third |> Question.changeset(%{answer: "Yes.", status: :answered, answered_by_rail: true}) |> Repo.update()

      {:ok, _sent, _run} = Pipeline.send_answers(system_scope(), Repo.reload!(run))

      html =
        render_component(RunConversation,
          id: "conv",
          task: task,
          runs: [Repo.reload!(run)],
          roles_map: roles_map,
          current_scope: scope,
          questions: Pipeline.list_questions(task, order_by: [asc: :inserted_at, asc: :id])
        )

      doc = Floki.parse_fragment!(html)

      assert [person] = Floki.find(doc, "[data-qa='answers-card'][data-from='person']")
      assert person |> Floki.find("[data-qa='human-bubble-sender']") |> Floki.text() == "You"

      assert ["Which database?", "Which region?"] =
               person |> Floki.find("[data-qa='answers-card-item'] p[title]") |> Floki.attribute("title")

      assert [_dismissed] = Floki.find(person, "[data-qa='answers-card-dismissed']")

      assert [rail] = Floki.find(doc, "[data-qa='answers-card'][data-from='rail']")
      assert Floki.text(rail) =~ "Behind a flag?"
      assert rail |> Floki.find("[data-qa='answers-card-citation']") |> Floki.text() =~ "a past answer"

      assert [bubble] = Floki.find(doc, "[data-qa='human-bubble']")
      assert Floki.text(bubble) =~ "You asked: why group by file?"
      refute html =~ ~s(data-qa="reminder-bubble")
    end
  end

  test "reads the agent's stream as a conversation, not as JSON", %{task: task, roles: roles, roles_map: roles_map} do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        conversation_id: "conv_stream",
        started_at: ~U[2026-09-09 10:00:00.000000Z],
        completed_at: ~U[2026-09-09 10:01:05.000000Z]
      })

    Pipeline.append_run_events(run.id, nil, [
      ~s({"type":"system","subtype":"init","session_id":"conv_stream","tools":[]}),
      ~s({"type":"assistant","message":{"content":[{"type":"text","text":"## Plan\\n\\n- **One** step"}]}}),
      ~s({"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/repo/a.ex"}}]}}),
      "[human] Looks good"
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    refute html =~ "&quot;type&quot;"
    assert html =~ "<strong>One</strong>"
    assert html =~ "Tool activity (1 step)"
    assert html =~ "Looks good"
  end

  # The run's own started_at is reset by every turn, so the figure a reader wants
  # is the turns added up, not the last one.
  test "the elapsed time is every turn the agent took, added up", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        started_at: ~U[2026-09-09 10:30:00.000000Z],
        completed_at: ~U[2026-09-09 10:30:20.000000Z]
      })

    for {started, ended} <- [
          {~U[2026-09-09 10:00:00.000000Z], ~U[2026-09-09 10:01:05.000000Z]},
          {~U[2026-09-09 10:30:00.000000Z], ~U[2026-09-09 10:30:20.000000Z]}
        ] do
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: task.id,
        stream_path: "/tmp/#{run.id}.ndjson",
        status: :finished,
        started_at: started
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(updated_at: ended)
      |> Repo.update!()
    end

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ ~s(data-elapsed-seconds="85")
    assert html =~ "1m 25s"
    refute html =~ "data-started-at"
  end

  test "a turn still running keeps counting in the browser", %{task: task, roles: roles, roles_map: roles_map} do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :running,
        started_at: ~U[2026-09-09 10:30:00.000000Z]
      })

    %OsProcess{}
    |> OsProcess.changeset(%{
      run_id: run.id,
      task_id: task.id,
      stream_path: "/tmp/#{run.id}.ndjson",
      status: :running,
      started_at: ~U[2026-09-09 10:30:00.000000Z]
    })
    |> Repo.insert!()

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ ~s(data-started-at="2026-09-09T10:30:00.000000Z")
    assert html =~ ~s(data-elapsed-seconds="0")
  end

  test "each turn is marked in the transcript with when it started and what it cost", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    first =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: task.id,
        stream_path: "/tmp/#{run.id}.ndjson",
        status: :finished,
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(updated_at: ~U[2026-09-09 10:00:30.000000Z])
      |> Repo.update!()

    second =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: task.id,
        stream_path: "/tmp/#{run.id}.ndjson",
        status: :finished,
        started_at: ~U[2026-09-09 11:00:00.000000Z]
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(updated_at: ~U[2026-09-09 11:02:00.000000Z])
      |> Repo.update!()

    Pipeline.append_run_events(run.id, first.id, ["[rail] the first turn", "[rail] still the first turn"])
    Pipeline.append_run_events(run.id, second.id, ["[rail] the second turn"])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ ~s(data-qa="turn-start")
    assert html =~ "Turn 1"
    assert html =~ "Turn 2"
    assert html =~ "30s"
    assert html =~ "2m 0s"
    assert html =~ ~s(data-at="2026-09-09T11:00:00.000000Z")
    assert html =~ "still the first turn"
  end

  test "a setup script reads as its output in one block, not as a turn of the agent's", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :failed,
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    setup =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: task.id,
        kind: :setup,
        command: "./scripts/setup-worktree.sh",
        exit_code: 1,
        stream_path: "/tmp/#{run.id}.log",
        status: :finished,
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })
      |> Repo.insert!()

    Pipeline.append_run_events(run.id, setup.id, ["Worktree slot \e[1m3\e[0m", "Cannot copy dishbooks_dev"])
    Pipeline.append_run_events(run.id, nil, ["[rail] the stage was not entered"])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    refute html =~ ~s(data-qa="turn-start")
    assert html =~ ~s(data-qa="command-block")
    assert html =~ "./scripts/setup-worktree.sh"
    assert html =~ "Failed · exit 1"
    assert html =~ "Worktree slot 3\nCannot copy dishbooks_dev"
    assert html =~ ~s(data-qa="rail-event")
  end

  # Plan's worktree setup writes beside its agent, so their lines arrive mixed; each still reads as one piece.
  test "a setup's lines landing between a Plan turn's leave that turn whole, and the setup one block", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:plan].id,
        status: :running,
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    [agent, setup] =
      for {kind, command} <- [agent: nil, setup: "./scripts/setup-worktree.sh"] do
        %OsProcess{}
        |> OsProcess.changeset(%{
          run_id: run.id,
          task_id: task.id,
          kind: kind,
          command: command,
          stream_path: "/tmp/#{run.id}-#{kind}.log",
          status: :running,
          started_at: ~U[2026-09-09 10:00:00.000000Z]
        })
        |> Repo.insert!()
      end

    text = &~s({"type":"assistant","message":{"content":[{"type":"text","text":"#{&1}"}]}})

    Pipeline.append_run_events(run.id, agent.id, [text.("Reading the ticket first.")])
    Pipeline.append_run_events(run.id, setup.id, ["Worktree slot 3"])
    Pipeline.append_run_events(run.id, agent.id, [text.("The ticket is saved.")])
    Pipeline.append_run_events(run.id, setup.id, ["Copied rail_dev"])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert [_one] = Regex.scan(~r/data-qa="turn-start"/, html)
    assert html =~ "Turn 1"
    refute html =~ "Turn 2"
    assert [_one] = Regex.scan(~r/data-qa="command-block"/, html)
    assert html =~ "Worktree slot 3\nCopied rail_dev"
    assert html =~ "Reading the ticket first."
    assert html =~ "The ticket is saved."
  end

  test "a CI run reads as CI", %{task: task, roles: roles, roles_map: roles_map} do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        started_at: DateTime.utc_now()
      })

    ci =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: task.id,
        kind: :ci,
        command: "mise run ci",
        exit_code: 0,
        stream_path: "/tmp/#{run.id}.log",
        status: :finished,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    Pipeline.append_run_events(run.id, ci.id, ["all gates passed"])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ ~r/>\s*CI\s*</
    assert html =~ "mise run ci"
  end

  test "each platform's CI and an engineer's platform check name their platform", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        started_at: DateTime.utc_now()
      })

    for {kind, platform, line} <- [
          {:ci, :ios, "iOS tests passed"},
          {:ci, :android, "lint failed"},
          {:check, :web, "built"}
        ] do
      process =
        %OsProcess{}
        |> OsProcess.changeset(%{
          run_id: run.id,
          task_id: task.id,
          kind: kind,
          platform: platform,
          command: "#{platform} #{kind}",
          exit_code: 0,
          stream_path: "/tmp/#{run.id}-#{platform}.log",
          status: :finished,
          started_at: DateTime.utc_now()
        })
        |> Repo.insert!()

      Pipeline.append_run_events(run.id, process.id, [line])
    end

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ "CI · iOS"
    assert html =~ "CI · Android"
    assert html =~ "Platform check · web"
  end

  test "an open CI block and an open Worktree setup block each render their output in a box that scrolls to its end",
       %{task: task, roles: roles, roles_map: roles_map} do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:review_lead].id,
        status: :running,
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    for {kind, command, line} <- [{:setup, "./bin/setup", "Cannot copy rail_dev"}, {:ci, "mise run ci", "1 failure"}] do
      process =
        %OsProcess{}
        |> OsProcess.changeset(%{
          run_id: run.id,
          task_id: task.id,
          kind: kind,
          command: command,
          exit_code: 1,
          stream_path: "/tmp/#{run.id}-#{kind}.log",
          status: :finished,
          started_at: ~U[2026-09-09 10:00:00.000000Z]
        })
        |> Repo.insert!()

      Pipeline.append_run_events(run.id, process.id, [line])
    end

    outputs =
      RunConversation
      |> render_component(id: "conv", task: task, runs: [run], roles_map: roles_map)
      |> Floki.parse_fragment!()
      |> Floki.find("pre[data-qa=command-output][phx-hook=CommandOutput]")

    assert [setup_id, ci_id] = Enum.map(outputs, &(&1 |> Floki.attribute("id") |> List.first()))
    assert setup_id != ci_id
    assert ["Cannot copy rail_dev", "1 failure"] = Enum.map(outputs, &Floki.text/1)
  end

  test "a setup script that passed keeps its output folded away until asked", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    setup =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: task.id,
        kind: :setup,
        command: "./bin/setup",
        exit_code: 0,
        stream_path: "/tmp/#{run.id}.log",
        status: :finished,
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })
      |> Repo.insert!()

    Pipeline.append_run_events(run.id, setup.id, ["all set"])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ "Passed"
    refute html =~ ~s(data-qa="command-output")
  end

  test "a setup script says whether it is still going or was stopped", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :running,
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    for {status, exit_code, line} <- [
          {:finished, -1, "was stopped"},
          {:finished, 124, "ran out of time"},
          {:running, nil, "still copying"}
        ] do
      setup =
        %OsProcess{}
        |> OsProcess.changeset(%{
          run_id: run.id,
          task_id: task.id,
          kind: :setup,
          command: "./bin/setup",
          exit_code: exit_code,
          stream_path: "/tmp/#{run.id}-#{status}.log",
          status: status,
          started_at: ~U[2026-09-09 10:00:00.000000Z]
        })
        |> Repo.insert!()

      Pipeline.append_run_events(run.id, setup.id, [line])
    end

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ "Stopped"
    assert html =~ "Timed out"
    assert html =~ "Running"
    assert html =~ ~s(phx-hook="Elapsed" data-started-at="2026-09-09T10:00:00.000000Z")
    assert html =~ "still copying"
  end

  # The page's tab says which run is being read, and a role whose turn has not
  # come has nothing to show rather than somebody else's transcript.
  test "a tab whose role has not run reads as nothing, not as the last run", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    Pipeline.append_run_events(run.id, nil, ["Plain words from the agent."])

    html =
      render_component(RunConversation,
        id: "conv",
        task: task,
        runs: [run],
        roles_map: roles_map,
        stage_run: nil
      )

    refute html =~ "Plain words from the agent."
  end

  test "tool activity names each step, reads paths from the worktree root and flags errors", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, task} = Pipeline.update_task(task, %{worktree_path: "/work/tree"})

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        conversation_id: "conv_tools",
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    Pipeline.append_run_events(run.id, nil, [
      "[tool] Read /work/tree/lib/rail.ex",
      "[tool] Bash mix test",
      "[tool] Read /work/tree/lib/rail_web.ex",
      "[tool error] File not found"
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ "Tool activity (3 steps)"
    assert html =~ "Read ×2, Bash"
    assert html =~ "pi-warning-circle"
  end

  test "Rail's own tools read by their names, a refused save among them", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        conversation_id: "conv_saves",
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    Pipeline.append_run_events(run.id, nil, [
      "[tool] mcp__rail__save_finding comment-saved-during-send · major",
      "[tool] mcp__rail__save_finding round-query-scope · high",
      ~s([tool error mcp__rail__save_finding] Refused, nothing saved. severity: "high" is not one of blocker, major, minor, nit.),
      "[tool] Read lib/rail.ex"
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    # A refused call is one call: its error line is flagged, never counted again.
    assert html =~ "Tool activity (3 steps)"
    assert html =~ "save_finding ×2, Read"
    refute html =~ "mcp__rail__"
    assert html =~ "pi-warning-circle"
  end

  test "the composer says the agent is thinking, and offers to stop it", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :running,
        conversation_id: "conv_thinking",
        started_at: DateTime.utc_now()
      })

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ ~s(id="thinking-banner")
    assert html =~ ~s(id="stop-run")
    refute html =~ ~s(id="queued-banner")
  end

  describe "a turn waiting for resources" do
    setup %{task: task, roles: roles} do
      {:ok, run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: roles[:engineer].id,
          status: :waiting_for_resources,
          conversation_id: "conv_waiting",
          started_at: ~U[2026-09-09 14:27:00.000000Z]
        })

      os_process =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: task.id,
          stream_path: "/tmp/#{run.id}.ndjson",
          status: :waiting_for_resources,
          started_at: ~U[2026-09-09 14:27:00.000000Z],
          queued_at: ~U[2026-09-09 14:27:00.000000Z],
          reserved_cpus: 2
        })

      %{run: run, os_process: os_process}
    end

    test "says so in the composer, the header and the transcript, and offers to stop it", %{
      task: task,
      run: run,
      os_process: os_process,
      roles_map: roles_map
    } do
      Pipeline.append_run_events(run.id, os_process.id, ["[rail] Turn 1 needs 2 CPUs and 4 GB."])

      html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

      assert html =~ ~s(id="waiting-banner")
      assert html =~ "engineer role is waiting for resources · 1st in line ·"
      assert html =~ ~s(data-started-at="2026-09-09T14:27:00.000000Z")
      assert html =~ ~s(id="stop-run")
      refute html =~ ~s(id="thinking-banner")
      assert html =~ ~s(data-qa="conversation-state-dot" data-state="waiting")
      assert html =~ "waiting for resources since"
      assert html =~ ~s(data-at="2026-09-09T14:27:00.000000Z")
    end

    test "a command waiting for resources says so rather than that it runs", %{
      task: task,
      run: run,
      os_process: os_process,
      roles_map: roles_map
    } do
      os_process |> Ecto.Changeset.change(kind: :ci, command: "mix ci") |> Repo.update!()
      Pipeline.append_run_events(run.id, os_process.id, ["[rail] CI needs 2 CPUs and 4 GB."])

      html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

      assert html =~ "Waiting for resources"
      refute html =~ ">\n            Running\n"
    end
  end

  test "the role row names the model and the account the conversation is on, with its tightest window, and each turn names its account",
       %{signed_in: signed_in, task: task, roles: roles, roles_map: roles_map} do
    work =
      signed_in.(
        "claude-opus-5-5",
        [
          {"Session", 90.0, DateTime.shift(DateTime.utc_now(), hour: 3)},
          {"Weekly", 31.0, DateTime.shift(DateTime.utc_now(), day: 4)}
        ],
        %{label: "work"}
      )

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :running,
        started_at: ~U[2026-09-09 14:05:00.000000Z]
      })

    turn =
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: task.id,
        backend_id: work.id,
        stream_path: "/tmp/#{run.id}.ndjson",
        status: :running,
        started_at: ~U[2026-09-09 14:05:00.000000Z]
      })

    Pipeline.append_run_events(run.id, turn.id, ["[rail] working"])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ ~r/id="conversation-model"[^>]*>\s*claude-opus-5-5/
    assert html =~ ~r/id="conversation-account"[^>]*title="Claude Code · work"/
    assert html =~ ~r/id="conversation-account".*<span class="truncate">work<\/span>.*Weekly 31%/s
    assert html =~ ~r/data-qa="turn-account">Claude Code · work</
  end

  describe "a turn waiting for usage" do
    setup %{task: task, roles: roles, roles_map: roles_map} do
      model = "claude-usage-#{System.unique_integer([:positive])}"
      {:ok, engineer} = Roles.update_role(system_scope(), roles[:engineer], %{model: model})
      soon = DateTime.utc_now() |> DateTime.shift(hour: 2) |> DateTime.truncate(:second)
      later = DateTime.utc_now() |> DateTime.shift(day: 3) |> DateTime.truncate(:second)

      {:ok, run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: engineer.id,
          status: :waiting_for_usage,
          started_at: ~U[2026-09-09 14:04:00.000000Z]
        })

      %{
        engineer: engineer,
        later: later,
        model: model,
        roles_map: Map.put(roles_map, engineer.id, engineer),
        run: run,
        soon: soon
      }
    end

    test "lists every account offering the model with its spent window and reset, the earliest first", %{
      signed_in: signed_in,
      task: task,
      model: model,
      roles_map: roles_map,
      run: run,
      soon: soon,
      later: later
    } do
      max = signed_in.(model, [{"Session", 0.0, soon}], %{label: "max-2"})
      work = signed_in.(model, [{"Weekly", 0.0, later}], %{label: "work"})
      ops = signed_in.(model, [], %{label: "ops", status: :signed_out})
      # Reset since the turn last tried, and not yet tried again.
      _roomy = signed_in.(model, [{"Weekly", 15.0, later}], %{label: "roomy"})
      _down = signed_in.(model, [], %{label: "down", status: :unavailable})

      waiting =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: task.id,
          stream_path: "/tmp/#{run.id}.ndjson",
          status: :waiting_for_usage,
          started_at: ~U[2026-09-09 14:04:00.000000Z],
          queued_at: ~U[2026-09-09 14:04:00.000000Z]
        })

      Pipeline.append_run_events(run.id, waiting.id, [
        "[rail] Every signed-in account offering #{model} has used up its usage."
      ])

      html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

      assert html =~ "waiting for usage since"
      assert html =~ ~s(data-qa="conversation-state-dot" data-state="waiting_for_usage")
      assert html =~ ~r/id="conversation-account".*no account yet/s
      assert html =~ "#{model} is used up on every signed-in account"

      assert [max_row, work_row, roomy_row, ops_row, down_row] =
               html |> Floki.parse_fragment!() |> Floki.find("[data-qa=usage-wait-account]") |> Enum.map(&Floki.text/1)

      assert roomy_row =~ "Weekly 15%" and roomy_row =~ "has room again"
      assert down_row =~ "unavailable" and down_row =~ "not waited on"

      assert max_row =~ "Claude Code · max-2" and max_row =~ "5-hour 0%"
      assert work_row =~ "Claude Code · work" and work_row =~ "Weekly 0%"
      assert ops_row =~ "Claude Code · ops" and ops_row =~ "signed out" and ops_row =~ "not waited on"
      assert html =~ ~r/id="usage-reset-#{max.id}"[^>]*data-earliest="true"/
      assert html =~ ~r/id="usage-reset-#{work.id}"[^>]*data-earliest="false"/
      refute html =~ ~s(id="usage-reset-#{ops.id}")

      assert html =~ ~s(id="usage-banner")
      assert html =~ "engineer role is waiting for usage"
      assert html =~ ~s(id="usage-banner-starts-at")
      assert html =~ ~s(data-at="#{DateTime.to_iso8601(soon)}")
      refute html =~ ~s(id="waiting-banner")
      refute html =~ ~s(id="usage-wait-stop")
    end

    test "a run that has just stopped waiting shows no wait", %{task: task, roles_map: roles_map, run: run} do
      html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

      refute html =~ ~s(id="usage-banner")
      refute html =~ ~s(id="usage-wait-card")
    end

    test "a resumed conversation waits on its own account, and offers to stop", %{
      signed_in: signed_in,
      task: task,
      model: model,
      roles_map: roles_map,
      run: run,
      later: later
    } do
      work = signed_in.(model, [{"Weekly", 0.0, later}], %{label: "work"})
      _elsewhere = signed_in.(model, [], %{label: "max-2"})
      {:ok, run} = Pipeline.update_run(run, %{conversation_id: "conv_pinned"})

      answered =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: task.id,
          backend_id: work.id,
          stream_path: "/tmp/#{run.id}.ndjson",
          status: :finished,
          started_at: ~U[2026-09-09 13:31:00.000000Z]
        })

      waiting =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: task.id,
          backend_id: work.id,
          stream_path: "/tmp/#{run.id}.ndjson",
          status: :waiting_for_usage,
          started_at: ~U[2026-09-09 14:10:00.000000Z],
          queued_at: ~U[2026-09-09 14:10:00.000000Z]
        })

      Pipeline.append_run_events(run.id, answered.id, ["[rail] the answered turn"])
      Pipeline.append_run_events(run.id, waiting.id, ["[rail] This conversation lives on Claude Code · work."])

      html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

      assert html =~ ~r/title="Claude Code · work">\s*This conversation lives on the work account/
      assert html =~ ~s(id="usage-wait-stop")

      assert [only] =
               html |> Floki.parse_fragment!() |> Floki.find("[data-qa=usage-wait-account]") |> Enum.map(&Floki.text/1)

      assert only =~ "Claude Code · work" and only =~ "Weekly 0%"
      refute html =~ "max-2"
      assert html =~ ~r/data-qa="turn-account">Claude Code · work</
    end
  end

  # A 400px floor overruns the column on an iPad, stacked or in landscape, and pushes the composer out.
  test "the chat pane takes whatever height its column leaves", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :running,
        conversation_id: "conv_pane_height",
        started_at: DateTime.utc_now()
      })

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert [class] = html |> Floki.parse_fragment!() |> Floki.attribute("#chat-pane-root", "class")
    classes = String.split(class)
    assert "min-h-0" in classes
    refute Enum.any?(classes, &(String.starts_with?(&1, "lg:min-h-") or String.starts_with?(&1, "min-h-[")))
  end

  test "wide agent replies and events wrap inside the sidebar, and code and tables keep their own box", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        conversation_id: "conv_wide",
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    long = String.duplicate("a", 200)
    columns = Enum.map_join(1..12, " | ", &"column_#{&1}")

    reply =
      Enum.join(
        [
          "See https://example.com/#{long}",
          "Edit `lib/rail_web/live/#{long}.ex`",
          "```\n#{long}\n```",
          "| #{columns} |\n|#{String.duplicate(" --- |", 12)}\n| #{columns} |"
        ],
        "\n\n"
      )

    Pipeline.append_run_events(run.id, nil, [
      ~s({"type":"assistant","message":{"content":[{"type":"text","text":#{Jason.encode!(reply)}}]}}),
      "[tool read_file] lib/rail.ex",
      "[error] could not open /srv/#{long}/file.ex",
      "[rail] That message was not delivered: #{long}",
      "[stderr] warning: could not read /srv/#{long}.beam"
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)
    doc = Floki.parse_fragment!(html)

    assert [pane] = Floki.attribute(doc, "#chat-messages", "class")
    assert ["overflow-y-auto", "overflow-x-hidden"] -- String.split(pane) == []

    assert [body] = Floki.attribute(doc, "[data-qa='role-bubble'] [data-qa='markdown-body']", "class")
    assert ["wrap-break-word", "prose-table:block", "prose-table:overflow-x-auto"] -- String.split(body) == []

    assert Floki.find(doc, "[data-qa='role-bubble'] pre") != []
    assert Floki.find(doc, "[data-qa='role-bubble'] table") != []

    assert [summary] = Floki.attribute(doc, "[data-qa='activity-tile'] button span.truncate", "class")
    refute "wrap-break-word" in String.split(summary)

    for selector <- ["[data-qa='error-event'] span.select-text", "[data-qa='rail-event'] span.select-text"] do
      assert [class] = Floki.attribute(doc, selector, "class")
      assert ["min-w-0", "wrap-break-word"] -- String.split(class) == []
    end

    assert [system] = Floki.attribute(doc, "[data-qa='system-event']", "class")
    assert "wrap-break-word" in String.split(system)
  end

  test "a message waiting on a working agent stacks under the thinking banner", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :running,
        conversation_id: "conv_queued",
        pending_chat: "Please add a test",
        started_at: DateTime.utc_now()
      })

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ ~s(id="thinking-banner")
    assert html =~ ~s(id="queued-banner")
    assert html =~ ~s(id="send-queued-now")
    assert html =~ "Please add a test"
    assert html =~ "(sends when #{roles[:engineer].name} is done)"
  end

  test "a message queued on a failed run waits for the role to run again", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        error: "The worktree setup script failed (Exited with code 1).",
        pending_chat: "Please add a test",
        started_at: DateTime.utc_now()
      })

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert [banner] = html |> Floki.parse_fragment!() |> Floki.find("#queued-banner")
    assert Floki.text(banner) =~ "(sends when #{roles[:engineer].name} runs again)"
  end

  test "a run whose role is unknown still reads, with what it spent", %{task: task, roles: roles} do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        conversation_id: "conv_unknown_role",
        usage: %{input_tokens: 1200, output_tokens: 300},
        started_at: ~U[2026-09-09 10:00:00.000000Z]
      })

    Pipeline.append_run_events(run.id, nil, ["Plain words from the agent."])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: %{})

    assert html =~ ~s(id="metadata-run-usage")
    assert html =~ "Plain words from the agent."
    assert html =~ ~s(id="conversation-role-#{run.role_id}")
  end

  test "a run with no conversation cannot be chatted with, but its stage can be retried", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        started_at: DateTime.utc_now()
      })

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ ~s(id="unavailable-banner")
    assert html =~ "has not started a conversation"
    assert html =~ ~s(id="retry-run")

    # A stage the task has left is not entered again from here.
    {:ok, planning} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:plan].id,
        status: :finished,
        started_at: DateTime.utc_now()
      })

    html = render_component(RunConversation, id: "conv", task: task, runs: [planning], roles_map: roles_map)

    assert html =~ ~s(id="unavailable-banner")
    refute html =~ ~s(id="retry-run")
  end

  # A failed curator holds Approve and Merge, so its Retry shows whether or not it has a conversation to resume.
  test "a curator that failed at Finalize offers Retry with why, and one at another stage or merged does not", %{
    project: project,
    task: task,
    roles_map: roles_map
  } do
    {:ok, curator} = Roles.get_role(project_id: project.id, stage: :curator)
    roles_map = Map.put(roles_map, curator.id, curator)
    {:ok, finalize} = Pipeline.update_task(task, %{stage: :finalize})

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: curator.id,
        status: :failed,
        error: "Curator exited with code 1: usage limit reached.",
        conversation_id: "sess_curator",
        started_at: DateTime.utc_now()
      })

    html = render_component(RunConversation, id: "conv", task: finalize, runs: [run], roles_map: roles_map)
    assert html =~ ~s(id="failed-banner")
    assert html =~ "usage limit reached."
    assert html =~ ~s(id="retry-run")

    {:ok, unexplained} = Pipeline.update_run(run, %{conversation_id: nil})
    html = render_component(RunConversation, id: "conv", task: finalize, runs: [unexplained], roles_map: roles_map)
    assert html =~ ~r/id="failed-banner".*usage limit reached\./s
    refute html =~ ~s(id="unavailable-banner")
    assert html =~ ~s(id="retry-run")

    for task <- [task, %{finalize | merged_at: DateTime.utc_now()}] do
      html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)
      refute html =~ ~s(id="retry-run")
    end
  end

  test "a run that failed says why in the conversation", %{task: task, roles: roles, roles_map: roles_map} do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:engineer].id,
        status: :finished,
        error: "claude reported error_during_execution: Eligibility check failed",
        started_at: DateTime.utc_now()
      })

    Pipeline.append_run_events(run.id, nil, [
      ~s({"type":"result","subtype":"error_during_execution","is_error":true,"result":"Eligibility check failed"})
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ ~s(data-qa="error-event")
    assert html =~ "claude reported error_during_execution: Eligibility check failed"

    # A result that spent nothing says only its status, with no dangling separator.
    assert html =~ ~r/\[result\] error_during_execution\s*</
  end

  test "a subagent is a line with its role, its description and what it saved, open while it works", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :plan})

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:plan].id,
        status: :running,
        conversation_id: "conv_plan",
        started_at: DateTime.utc_now()
      })

    call = fn id, type, description ->
      ~s({"type":"assistant","message":{"content":[{"type":"tool_use","id":"#{id}","name":"Task","input":{"subagent_type":"#{type}","description":"#{description}"}}]}})
    end

    within = fn id, block -> ~s({"type":"assistant","parent_tool_use_id":"#{id}","message":{"content":[#{block}]}}) end

    Pipeline.append_run_events(run.id, nil, [
      call.("toolu_pm", "product", "wrote the ticket"),
      within.("toolu_pm", ~s({"type":"text","text":"Reading the issue."})),
      within.("toolu_pm", ~s({"type":"tool_use","id":"toolu_t","name":"mcp__rail__save_ticket","input":{"title":"T"}})),
      ~s({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_pm","content":"Saved."}]}}),
      call.("toolu_ar", "architect", "plan from the ticket"),
      within.("toolu_ar", ~s({"type":"tool_use","id":"toolu_p","name":"mcp__rail__save_plan","input":{"plan":"x"}})),
      ~s({"type":"user","parent_tool_use_id":"toolu_ar","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_p","is_error":true,"content":"Refused, nothing saved. plan: must open with the heading."}]}}),
      ~s({"type":"assistant","message":{"content":[{"type":"text","text":"The ticket is saved."}]}})
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], stage_run: run, roles_map: roles_map)

    assert html =~
             ~r/id="subagent-[^"]+" data-qa="subagent-block" data-status="done".*Product.*wrote the ticket.*ticket saved/s

    # Plan is still working, so the Designer may yet be handed its part: nothing reads as skipped.
    refute html =~ ~s(data-status="skipped")
    assert html =~ ~r/data-status="running".*Architect.*plan from the ticket/s

    # The finished Product line is closed; the Architect still working is open on its own transcript.
    refute html =~ "Reading the issue."
    assert html =~ ~s(data-qa="subagent-transcript")
    assert html =~ ~r/id="activity-tile-1-0".*save_plan.*pi-warning-circle/s
    assert html =~ "The ticket is saved."
  end

  test "a stopped Plan run with no options saved says the Designer was skipped, before the Architect's line", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:plan].id,
        status: :finished,
        started_at: DateTime.utc_now()
      })

    Pipeline.append_run_events(run.id, nil, [
      "[subagent toolu_p] product · write the ticket",
      "[subagent end toolu_p]",
      "[subagent toolu_a] architect · plan from the ticket",
      "[subagent end toolu_a]"
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], stage_run: run, roles_map: roles_map)

    assert html =~ ~r/Product.*data-status="skipped".*Designer.*no screen changes in this task.*Architect/s
  end

  test "an Architect handed its part before the Designer does not make the design read as skipped", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    design_dir = Path.join(task.scratch_path, "design")
    File.mkdir_p!(design_dir)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    File.write!(Path.join(design_dir, "manifest.json"), ~s({"options": [{"key": "rows", "title": "Rows"}]}))

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:plan].id,
        status: :finished,
        started_at: DateTime.utc_now()
      })

    Pipeline.append_run_events(run.id, nil, [
      "[subagent toolu_a] architect · plan from the ticket",
      "[subagent toolu_d] designer · three options",
      "[subagent end toolu_a]",
      "[subagent end toolu_d]"
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], stage_run: run, roles_map: roles_map)

    assert html =~ ~r/Architect.*Designer.*three options/s
    refute html =~ ~s(data-status="skipped")
  end

  test "Review's subagents read by their roles, each with the work it was given and an explorer numbered by its browser",
       %{task: task, roles: roles, roles_map: roles_map} do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:review_lead].id,
        status: :finished,
        conversation_id: "conv_review",
        started_at: DateTime.utc_now()
      })

    Pipeline.append_run_events(run.id, nil, [
      "[subagent toolu_c] code-reviewer · Read the branch against the plan",
      "[subagent end toolu_c]",
      "[subagent toolu_x] explorer · explorer-2: Check 3, the toolbar at 1280px",
      "[subagent end toolu_x]",
      "[subagent toolu_e] engineer · Fix the 4 findings ruled Fix",
      "[subagent end toolu_e]",
      "[subagent toolu_r] demo-recorder · Record the shot list",
      "[subagent end toolu_r]"
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], stage_run: run, roles_map: roles_map)

    assert [
             {"Code reviewer", "Read the branch against the plan"},
             {"QA explorer 2", "Check 3, the toolbar at 1280px"},
             {"Engineer", "Fix the 4 findings ruled Fix"},
             {"Demo recorder", "Record the shot list"}
           ] =
             html
             |> Floki.parse_fragment!()
             |> Floki.find("[data-qa=subagent-block]")
             |> Enum.map(
               &{&1 |> Floki.find("[data-qa=subagent-name]") |> Floki.text() |> String.trim(),
                &1 |> Floki.find("[data-qa=subagent-description]") |> Floki.text() |> String.trim()}
             )
  end

  test "what Rail did to a browser reads as a column of verbs, a step set under its instruction and a refusal marked", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:review_lead].id,
        status: :finished,
        conversation_id: "conv_driving",
        started_at: DateTime.utc_now()
      })

    Pipeline.append_run_events(run.id, nil, [
      "[browser] look",
      "[qa] plan 3 checks",
      "[qa] check send-once passed",
      "[browser]   CLICK \"Save changes\"",
      "[browser] REFUSED \"Save changes\" is covered",
      "[demo] goto http://localhost:4000/bills/new"
    ])

    doc =
      RunConversation
      |> render_component(id: "conv", task: task, runs: [run], stage_run: run, roles_map: roles_map)
      |> Floki.parse_fragment!()

    assert [
             {"instruction", "look", ""},
             {"instruction", "plan", "3 checks"},
             {"instruction", "check", "send-once passed"},
             {"step", "CLICK", "\"Save changes\""},
             {"instruction", "REFUSED", "\"Save changes\" is covered"},
             {"instruction", "goto", "http://localhost:4000/bills/new"}
           ] =
             doc
             |> Floki.find("[data-qa=driving-step]")
             |> Enum.map(fn step ->
               [verb, rest] =
                 step |> Floki.children() |> Enum.filter(&is_tuple/1) |> Enum.map(&String.trim(Floki.text(&1)))

               {step |> Floki.attribute("data-step") |> hd(), verb, rest}
             end)

    assert [_refused] = Floki.find(doc, "[data-qa=driving-verb].bg-amber-100")
    assert [_check, _plan] = Floki.find(doc, "[data-qa=driving-verb].bg-emerald-100")
    assert [_click] = Floki.find(doc, "[data-qa=driving-verb].bg-slate-100")
  end

  test "a subagent with a type Rail does not know reads by its type", %{task: task, roles: roles, roles_map: roles_map} do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:plan].id,
        status: :finished,
        conversation_id: "conv_general",
        started_at: DateTime.utc_now()
      })

    Pipeline.append_run_events(run.id, nil, [
      "[subagent toolu_g] general-purpose · look around",
      "[subagent end toolu_g] Ran out",
      "[subagent toolu_d] designer · three options",
      "[within toolu_d] [tool] mcp__rail__save_design_option rows",
      "[within toolu_d] [tool] mcp__rail__save_design_option rows",
      "[subagent end toolu_d]",
      "[subagent toolu_a] architect · plan for Rows"
    ])

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], stage_run: run, roles_map: roles_map)

    assert html =~ ~r/data-status="failed".*General Purpose.*look around/s

    # A Designer line before the Architect's means there was a screen, so none is marked skipped; a re-save is one option.
    assert html =~ ~r/data-status="done".*Designer.*three options.*1 option/s
    refute html =~ "skipped"
  end

  test "a Plan run with no conversation can be retried, since its brief starts it again", %{
    task: task,
    roles: roles,
    roles_map: roles_map
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :plan})

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: roles[:plan].id,
        status: :finished,
        started_at: DateTime.utc_now()
      })

    html = render_component(RunConversation, id: "conv", task: task, runs: [run], roles_map: roles_map)

    assert html =~ ~s(id="retry-run")
  end

  describe "plan comments" do
    setup %{task: task, roles: roles} do
      dir = Path.join(task.scratch_path, "design")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(task.scratch_path) end)

      File.write!(
        Path.join(dir, "manifest.json"),
        ~s({"options": [{"key": "waiting-lanes", "title": "Lanes by what they wait on"}]})
      )

      File.write!(Path.join(dir, "picked"), "waiting-lanes")

      {:ok, plan} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: roles[:plan].id,
          status: :finished,
          stage_outcome: :done,
          conversation_id: "conv_plan_comments",
          started_at: DateTime.utc_now()
        })

      {:ok, reader} =
        Users.register_oauth_user(%{github_id: "gh_cnv_pcm", login: "maya", name: "Maya", email: "m@example.com"})

      scope = user_scope(user: reader)

      {:ok, _comment} =
        Pipeline.create_plan_comment(scope, plan, %{
          target: :design,
          option_key: "waiting-lanes",
          selector: "#group-by-project",
          element_text: "Group by project",
          element_tag: "label",
          capture: %{html: "<label>Group by project</label>", width: 160, height: 20},
          body: "Turn this on by default."
        })

      %{plan: plan, scope: scope}
    end

    test "the reader's unsent comments wait above the composer on the Plan run, and on no other run", %{
      task: task,
      roles: roles,
      roles_map: roles_map,
      plan: plan,
      scope: scope
    } do
      html =
        render_component(RunConversation,
          id: "conv",
          task: task,
          runs: [plan],
          roles_map: roles_map,
          current_scope: scope
        )

      doc = Floki.parse_fragment!(html)

      # The tray opens folded: its count and Send show, and its rows wait for the fold.
      assert doc |> Floki.find("#plan-comment-tray-fold[aria-expanded='false']") |> length() == 1
      assert doc |> Floki.find("#plan-comment-tray-count") |> Floki.text() == "1"
      assert doc |> Floki.find("#send-plan-comments") |> Floki.text() =~ "Send 1"
      assert Floki.find(doc, "[data-qa='plan_comment_row']") == []
      assert :binary.match(html, "plan-comment-tray") < :binary.match(html, "composer-root")

      html =
        render_component(RunConversation,
          id: "conv",
          task: task,
          runs: [plan],
          roles_map: roles_map,
          current_scope: scope,
          tray_open: true
        )

      assert html |> Floki.parse_fragment!() |> Floki.find("#plan-comment-tray") |> Floki.text() =~
               "Turn this on by default."

      {:ok, engineer} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: roles[:engineer].id,
          status: :finished,
          conversation_id: "conv_engineer_pcm",
          started_at: DateTime.utc_now()
        })

      html =
        render_component(RunConversation,
          id: "conv",
          task: task,
          runs: [engineer],
          roles_map: roles_map,
          current_scope: scope
        )

      refute html =~ "plan-comment-tray"

      html = render_component(RunConversation, id: "conv", task: task, runs: [plan], roles_map: roles_map)
      refute html =~ "plan-comment-tray"
    end

    test "a sent round renders as a card under its sender, and a plain message as the plain bubble", %{
      task: task,
      roles_map: roles_map,
      plan: plan,
      scope: scope
    } do
      [comment] = Pipeline.list_plan_comments(scope, task)
      message = Rail.Pipeline.Schemas.PlanComment.calculate_message([comment], Pipeline.read_design(task, pages: false))
      tag = "[human:#{scope.user.id}]"
      Pipeline.append_run_events(plan.id, nil, Enum.map(String.split(message, "\n"), &"#{tag} #{&1}"))
      Pipeline.append_run_events(plan.id, nil, ["[rail] ok", "#{tag} 1 comment on the design, I think."])

      html =
        render_component(RunConversation,
          id: "conv",
          task: task,
          runs: [plan],
          roles_map: roles_map,
          current_scope: scope
        )

      doc = Floki.parse_fragment!(html)

      assert [card] = Floki.find(doc, "[data-qa='plan_comment_card']")
      assert Floki.text(card) =~ "You"
      assert Floki.text(card) =~ "1 comment on the design"
      assert Floki.text(card) =~ "Lanes by what they wait on"
      assert Floki.text(card) =~ "#group-by-project"
      assert Floki.text(card) =~ "Turn this on by default."
      assert [bubble] = Floki.find(doc, "[data-qa='human-bubble']")
      assert Floki.text(bubble) =~ "1 comment on the design, I think."
    end

    test "where the Plan chat cannot take a message the rows stay with Remove, Send goes, and the banner says why", %{
      task: task,
      roles_map: roles_map,
      plan: plan,
      scope: scope
    } do
      Repo.update_all(from(r in Rail.Pipeline.Schemas.Run, where: r.id == ^plan.id), set: [conversation_id: nil])
      plan = Repo.reload!(plan)

      html =
        render_component(RunConversation,
          id: "conv",
          task: task,
          runs: [plan],
          roles_map: roles_map,
          current_scope: scope,
          tray_open: true
        )

      assert html =~ "Turn this on by default."
      assert html =~ "remove-plan-comment-"
      refute html =~ "send-plan-comments"
      assert html =~ ~s(id="unavailable-banner")
      assert html =~ "has not started a conversation"
    end
  end

  describe "the Review tray" do
    setup %{conn: conn, project: project, task: task, roles: roles} do
      # Git is only ever asked through Rail.Git, so the worktree is a plain directory, on a branch that has
      # changed nothing against main yet: no commits, an empty diff, nothing uncommitted.
      worktree = Path.join(task.scratch_path, "worktree")
      Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)

      stub(Git, :load_branch_history, fn _task, _rounds ->
        %{base: "main", head: nil, commits: [], files: 0, additions: 0, deletions: 0}
      end)

      stub(Git, :load_diff, fn _scope, _task, _filter, _previous -> {:ok, []} end)
      # Nothing the findings name is on the branch, so none of their places has lines to show.
      stub(Git, :load_diff_hunks, fn _scope, _task, ranges -> Enum.map(ranges, fn _range -> nil end) end)
      stub(Git, :branch_fingerprint, fn _worktree_path -> %{head_sha: String.duplicate("a", 40), dirty_digest: ""} end)
      stub(Git, :worktree_dirty?, fn _worktree_path -> false end)

      {:ok, task} = Pipeline.update_task(task, %{stage: :review, worktree_path: worktree})
      on_exit(fn -> File.rm_rf(task.scratch_path) end)

      {:ok, run} =
        Pipeline.create_run(%{
          task_id: task.id,
          role_id: roles[:review_lead].id,
          status: :finished,
          stage_outcome: :done,
          conversation_id: "sess_review_tray",
          started_at: DateTime.utc_now()
        })

      [ada, grace] =
        for name <- ["ada", "grace"] do
          {:ok, user} =
            Users.register_oauth_user(%{
              github_id: "gh_rct_#{name}_run-conversation",
              login: "#{name}-run-conversation",
              email: "#{name}-run-conversation@rct.example"
            })

          {:ok, user} = Users.update_user(system_scope(), user, %{project_ids: [project.id]})
          user
        end

      code = %{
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
      }

      {:ok, crash} = Pipeline.save_finding(task, Map.merge(code, %{key: "nil-crash", title: "Nil crashes the page"}))
      {:ok, nit} = Pipeline.save_finding(task, Map.merge(code, %{key: "a-nit", title: "A nit"}))
      {:ok, _pass} = Pipeline.save_review(task)
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), crash, :fix)
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), nit, :skip)
      File.mkdir_p!(Path.join([task.scratch_path, "qa", "screens", "toolbar"]))
      File.write!(Path.join([task.scratch_path, "qa", "screens", "toolbar", "1.jpg"]), "jpeg")
      {:ok, _shot} = Pipeline.save_screen(task, %{key: "toolbar", label: "Toolbar", file: "screens/toolbar/1.jpg"})
      diff = %{path: "lib/a.ex", line_kind: :added, line: 3, line_text: "x = 1", filter: :branch}

      %{
        task: task,
        run: run,
        ada: user_scope(user: ada),
        grace: user_scope(user: grace),
        ada_conn: log_in_user(conn, ada),
        grace_conn: log_in_user(build_conn(), grace),
        diff: diff
      }
    end

    test "two readers see the same Fix findings and only their own comments, and one's Send leaves the other's", %{
      task: task,
      ada: ada,
      grace: grace,
      ada_conn: ada_conn,
      grace_conn: grace_conn,
      diff: diff
    } do
      {:ok, _mine} = Pipeline.create_diff_comment(ada, task, Map.put(diff, :body, "Ada's."))
      {:ok, _theirs} = Pipeline.create_screen_comment(grace, task, %{"key" => "toolbar", "body" => "Grace's."})

      {:ok, ada_view, _html} = live(ada_conn, ~p"/tasks/#{task.id}")
      {:ok, grace_view, _html} = live(grace_conn, ~p"/tasks/#{task.id}")
      _settled = render(ada_view)
      _settled = render(grace_view)

      for view <- [ada_view, grace_view] do
        view |> element("#review-send-tray-fold") |> render_click()
        assert has_element?(view, "#review-tray-finding-nil-crash", "Nil crashes the page")
        refute has_element?(view, "#review-tray-finding-a-nit")
      end

      assert has_element?(ada_view, "#review-send-tray [data-kind=diff]", "Ada's.")
      refute has_element?(ada_view, "#review-send-tray", "Grace's.")
      assert has_element?(grace_view, "#review-send-tray [data-kind=screen]", "Grace's.")
      refute has_element?(grace_view, "#review-send-tray", "Ada's.")

      expect(Tools, :start_os_process, fn spawned, ["-p", prompt | _rest] ->
        assert prompt =~ "Ada's."
        refute prompt =~ "Grace's."
        {:ok, %OsProcess{run: %{spawned | status: :running}}}
      end)

      ada_view |> element("#send-review-tray", "Send 2") |> render_click()
      _settled = render(ada_view)

      # The tray empties: the Fix finding and the comments went out, and nothing waits to be sent mid-round.
      refute has_element?(ada_view, "#review-send-tray [data-qa=review_tray_comment]")
      refute has_element?(ada_view, "#review-tray-finding-nil-crash")
      assert has_element?(ada_view, "#review-send-tray", "Nothing to send")
      refute has_element?(ada_view, "#send-review-tray")
      refute has_element?(ada_view, "#finish-review")
      assert has_element?(ada_view, "#review-send-tray-hint", "The Review lead is working. Send waits until it stops.")
      assert [%{status: :unsent}] = Pipeline.list_screen_comments(grace, task)
    end

    test "a ruling changed in one tab updates the other reader's tray", %{
      task: task,
      ada_conn: ada_conn,
      grace_conn: grace_conn
    } do
      {:ok, grace_view, _html} = live(grace_conn, ~p"/tasks/#{task.id}")
      {:ok, ada_view, _html} = live(ada_conn, ~p"/tasks/#{task.id}")

      ada_view |> element("#finding-a-nit") |> render_click()
      ada_view |> element("#decide-fix-a-nit") |> render_click()
      _settled = render(grace_view)
      _settled = render(grace_view)

      grace_view |> element("#review-send-tray-fold") |> render_click()
      assert has_element?(grace_view, "#review-tray-finding-a-nit")
    end

    # Cleanup in another tab takes the branch away under a page still showing Send.
    test "Open shows the finding in Findings, a Screen row opens its state in the screen view, and a Send on a page drawn before the task was cleaned up says so and sends nothing",
         %{task: task, ada: ada, ada_conn: ada_conn, diff: diff} do
      {:ok, _mine} = Pipeline.create_screen_comment(ada, task, %{"key" => "toolbar", "body" => "Fold it."})
      {:ok, _comment} = Pipeline.create_diff_comment(ada, task, Map.put(diff, :body, "One more thing."))
      {:ok, view, _html} = live(ada_conn, ~p"/tasks/#{task.id}")
      _settled = render(view)
      view |> element("#review-item-screens") |> render_click()
      view |> element("#review-send-tray-fold") |> render_click()

      view |> element("#review-tray-finding-nil-crash") |> render_click()
      _settled = render(view)

      assert has_element?(view, "#review-pane[data-item=findings]")
      assert has_element?(view, "#finding-nil-crash[aria-current=true]")

      view |> element("[data-qa=review_tray_screen]", "Toolbar") |> render_click()
      _settled = render(view)

      assert has_element?(view, "#screen-view-name", "Toolbar")
      assert has_element?(view, "#screen-view [data-qa=screen_comment]", "Fold it.")

      {:ok, _cleaned} = Pipeline.update_task(task, %{cleaned_up_at: DateTime.utc_now()})
      reject(Tools, :start_os_process, 2)

      view |> element("#send-review-tray") |> render_click()

      assert has_element?(view, "#review-send-tray-hint", "cleaned up")
    end

    test "Remove takes a comment out, and a diff, screen or finding comment saved in another tab appears without a reload, a finding's opening its finding",
         %{task: task, ada: ada, grace: grace, ada_conn: ada_conn, diff: diff} do
      {:ok, view, _html} = live(ada_conn, ~p"/tasks/#{task.id}")
      refute has_element?(view, "[data-qa=review_tray_comment]")

      {:ok, comment} = Pipeline.create_diff_comment(ada, task, Map.put(diff, :body, "From another tab."))
      _settled = render(view)

      view |> element("#review-send-tray-fold") |> render_click()
      assert has_element?(view, "#review-tray-diff-#{comment.id}", "From another tab.")

      {:ok, screen} = Pipeline.create_screen_comment(ada, task, %{"key" => "toolbar", "body" => "Fold it."})
      _settled = render(view)

      view |> element("#remove-review-tray-diff-#{comment.id}") |> render_click()
      view |> element("#remove-review-tray-screen-#{screen.id}") |> render_click()

      refute has_element?(view, "[data-qa=review_tray_comment]")
      assert Pipeline.list_diff_comments(ada, task, unsent: true) == []

      # Under Findings the conversation is only its trays.
      view
      |> with_target("#conversation-tray")
      |> render_click("remove_review_tray_comment", %{"kind" => "diff", "id" => "x"})

      refute has_element?(view, "[data-qa=review_tray_comment]")

      view |> element("#review-item-screens") |> render_click()
      nit = Repo.get_by!(Finding, task_id: task.id, key: "a-nit")

      {:ok, %{id: comment_id}} =
        Pipeline.create_finding_comment(ada, task, %{"finding_id" => nit.id, "piece" => "rule", "body" => "Too wide."})

      {:ok, _theirs} =
        Pipeline.create_finding_comment(grace, task, %{"finding_id" => nit.id, "piece" => "fix", "body" => "Grace's."})

      _settled = render(view)

      assert has_element?(view, "#review-tray-finding-#{comment_id}", "A nit")
      assert has_element?(view, "#review-tray-finding-#{comment_id}", "Rule")
      refute has_element?(view, "#review-send-tray", "Grace's.")

      view |> element("#review-tray-finding-#{comment_id} [data-qa=review_tray_finding_comment]") |> render_click()
      _settled = render(view)

      assert has_element?(view, "#review-pane[data-item=findings]")
      assert has_element?(view, "#finding-a-nit[aria-current=true]")
      assert has_element?(view, "[data-qa=finding_rule_text] [data-qa=document_comment]", "Too wide.")

      view |> element("#remove-review-tray-finding-#{comment_id}") |> render_click()
      _settled = render(view)

      refute has_element?(view, "#review-tray-finding-#{comment_id}")
      refute has_element?(view, "[data-qa=finding_rule_text] [data-qa=document_comment]")
      assert Pipeline.list_finding_comments(ada, task) == []
    end

    test "a Send that cannot file the issue names the finding, sends nothing and leaves its New issue row", %{
      task: task,
      ada: ada,
      ada_conn: ada_conn,
      diff: diff
    } do
      nit = Repo.get_by!(Finding, task_id: task.id, key: "a-nit")
      {:ok, _ruled} = Pipeline.decide_finding(system_scope(), nit, :new_issue)
      {:ok, _mine} = Pipeline.create_diff_comment(ada, task, Map.put(diff, :body, "Ada's."))

      {:ok, view, _html} = live(ada_conn, ~p"/tasks/#{task.id}")
      _settled = render(view)
      view |> element("#review-send-tray-fold") |> render_click()
      assert has_element?(view, "#review-tray-new-issue-a-nit", "A nit")

      expect(Issues, :create_issue, fn _scope, _project, _attrs -> {:error, %Ecto.Changeset{}} end)
      reject(Tools, :start_os_process, 2)
      view |> element("#send-review-tray", "Send 3") |> render_click()

      assert has_element?(view, "#review-send-tray-hint", "Rail could not file the issue for “A nit”. Nothing was sent.")
      assert has_element?(view, "#review-tray-new-issue-a-nit")
      assert has_element?(view, "#review-send-tray [data-kind=diff]", "Ada's.")
    end

    # A tab that lost a Send to another one was told the lead works, and still says so after the lead stopped.
    test "the tray opens folded and unfolds and folds again, a Send refused says why in its hint, and the reason goes once the stage hands on a new gate",
         %{task: task, run: run, ada_conn: ada_conn} do
      {:ok, view, _html} = live(ada_conn, ~p"/tasks/#{task.id}")
      _settled = render(view)

      assert has_element?(view, "#review-send-tray-fold[aria-expanded='false']")
      assert has_element?(view, "#review-send-tray-count", "1")
      assert has_element?(view, "#send-review-tray")
      refute has_element?(view, "#review-tray-finding-nil-crash")

      view |> element("#review-send-tray-fold") |> render_click()
      assert has_element?(view, "#review-send-tray-fold[aria-expanded='true']")
      assert has_element?(view, "#review-tray-finding-nil-crash")
      view |> element("#review-send-tray-fold") |> render_click()
      refute has_element?(view, "#review-tray-finding-nil-crash")

      expect(Tools, :start_os_process, fn _spawned, _argv -> {:error, :dispatch_disabled} end)
      view |> element("#send-review-tray") |> render_click()

      assert has_element?(view, "#review-send-tray-hint", "Dispatch is off, so the Review lead was not resumed.")

      expect(Pipeline, :start_fix_round, fn _scope, _run -> {:error, :stage_running} end)
      view |> element("#send-review-tray") |> render_click()
      assert has_element?(view, "#review-send-tray-hint", "The Review lead is working. Send waits until it stops.")

      # The stage hands the page its gate in a message of its own, which queues behind the first render.
      for status <- [:running, :finished] do
        {:ok, _run} = run |> Repo.reload!() |> Pipeline.update_run(%{status: status})
        send(view.pid, {:pipeline_changed, task.id})
        _reloaded = render(view)
        _settled = render(view)
      end

      refute has_element?(view, "#review-send-tray-hint", "The Review lead is working.")

      assert has_element?(
               view,
               "#review-send-tray-hint",
               "The Review lead is idle and starts a fix round on these at once."
             )

      assert has_element?(view, "#send-review-tray:not([disabled])")
    end

    test "after Finish review the conversation stays open, and a comment's Send resumes the lead", %{
      task: task,
      run: run,
      ada: ada,
      ada_conn: ada_conn,
      diff: diff
    } do
      Repo.update_all(from(f in Finding, where: f.task_id == ^task.id), set: [decision: :skip])
      {:ok, view, _html} = live(ada_conn, ~p"/tasks/#{task.id}?item=plan")
      # The stage hands the page its tray in a message of its own, which queues behind the first render.
      _settled = render(view)

      view |> element("#finish-review") |> render_click()
      _settled = render(view)

      refute has_element?(view, "#review-send-tray")
      assert has_element?(view, "#composer-root")

      # At Finalize the conversation still talks to the review agent, whose tray is where comments are sent from.
      {:ok, _comment} = Pipeline.create_diff_comment(ada, task, Map.put(diff, :body, "One more thing."))
      _settled = render(view)

      expect(Tools, :start_os_process, fn spawned, ["-p", prompt | _rest] ->
        assert prompt =~ "One more thing."
        {:ok, %OsProcess{run: %{spawned | status: :running}}}
      end)

      view |> element("#send-review-tray", "Send 1") |> render_click()

      assert %{status: :running} = Repo.reload!(run)
      assert %{stage: :finalize} = Repo.reload!(task)
    end

    test "a Send reads back as the card of what it sent, and one refused while a plan waits says what to do", %{
      task: task,
      run: run,
      ada: ada,
      ada_conn: ada_conn,
      diff: diff
    } do
      {:ok, _mine} = Pipeline.create_diff_comment(ada, task, Map.put(diff, :body, "Name it."))
      # The card is a message in the conversation, which only the Plan item shows in full, beside it.
      {:ok, view, _html} = live(ada_conn, ~p"/tasks/#{task.id}?item=plan")
      # The stage hands the page its tray in a message of its own, which queues behind the first render.
      _settled = render(view)

      expect(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: %{spawned | status: :running}}} end)
      view |> element("#send-review-tray", "Send 2") |> render_click()
      _settled = render(view)

      assert has_element?(view, "[data-qa=review_send_card]", "sent 1 finding and 1 comment")
      assert has_element?(view, "[data-qa=review_send_card_row]", "Nil crashes the page")
      assert has_element?(view, "[data-qa=review_send_card_row]", "Name it.")
      refute has_element?(view, "[data-qa=human-bubble]", "Sent 1 finding")

      {:ok, _again} = Pipeline.create_diff_comment(ada, task, Map.put(diff, :body, "And this."))
      {:ok, _idle} = run |> Repo.reload!() |> Pipeline.update_run(%{status: :finished, stage_outcome: :done})
      {:ok, view, _html} = live(ada_conn, ~p"/tasks/#{task.id}?item=plan")
      _settled = render(view)

      expect(Pipeline, :start_fix_round, fn _scope, _run -> {:error, :fix_plan_waiting} end)
      view |> element("#send-review-tray", "Send 1") |> render_click()

      assert has_element?(
               view,
               "#review-send-tray-hint",
               "Nothing changed since the fix plan was saved. Approve the plan, change a ruling or add a comment."
             )
    end
  end
end
