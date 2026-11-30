defmodule Rail.Pipeline.Actions.AnswerQuestionTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :get_or_create_worktree, fn _project, task -> {:ok, task.worktree_path} end)

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)

    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Answer Question Issue"})
    {:ok, task} = Pipeline.create_task(issue, :engineer)

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :blocked_on_input,
        conversation_id: "sess_answer_question",
        started_at: DateTime.utc_now()
      })

    test_pid = self()

    # A sent round resumes the run in the background, which each test that sends one waits for, so it never outlives
    # the test's stubs.
    stub(Tools, :start_os_process, fn spawned, _argv ->
      send(test_pid, {:resumed, spawned.id})
      {:ok, %OsProcess{run: spawned}}
    end)

    run = Repo.preload(run, task: :issue)

    %{project: project, task: task, role: role, run: run}
  end

  test "records the answer and tells the agent nothing", %{run: run} do
    question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})

    assert {:ok, %Question{status: :answered, answer: "Postgres", answered_at: %DateTime{}}} =
             Pipeline.answer_question(system_scope(), question, "Postgres")

    assert Pipeline.list_run_events(run) == []
  end

  test "an answer can be pictures alone, kept in the task's attachments folder", %{run: run} do
    on_exit(fn -> File.rm_rf(run.task.scratch_path) end)
    question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which layout?"})

    assert {:ok, %Question{status: :answered, answer: nil, images: [file]}} =
             Pipeline.answer_question(system_scope(), question, " ", images: [%{name: "Mock.PNG", data: "PNG"}])

    assert file =~ ~r/\A[0-9a-f-]{36}\.png\z/
    assert File.read!(Path.join([run.task.scratch_path, "attachments", file])) == "PNG"

    assert {:error, :not_an_image} =
             Pipeline.answer_question(system_scope(), question, "See", images: [%{name: "spec.pdf", data: "PDF"}])
  end

  test "a changed answer keeps the pictures it is told to and adds new ones after them", %{run: run} do
    on_exit(fn -> File.rm_rf(run.task.scratch_path) end)
    question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which layout?"})
    images = [%{name: "a.png", data: "A"}, %{name: "b.png", data: "B"}]

    {:ok, %Question{images: [a, _b]} = answered} =
      Pipeline.answer_question(system_scope(), question, "This", images: images)

    assert {:ok, ^answered} = Pipeline.answer_question(system_scope(), answered, "This", attachments: answered.images)

    assert {:ok, %Question{images: [^a, c]}} =
             Pipeline.answer_question(system_scope(), answered, "This",
               attachments: [a],
               images: [%{name: "c.webp", data: "C"}]
             )

    assert c =~ ~r/\.webp\z/

    assert {:error, :attachment_not_found} =
             Pipeline.answer_question(system_scope(), answered, "This", attachments: ["../../etc/passwd"])
  end

  test "an empty answer is not an answer", %{run: run} do
    question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})

    assert {:error, :empty_answer} = Pipeline.answer_question(system_scope(), question, "   ")
  end

  test "an answered question takes a replacement until it is sent", %{run: run} do
    question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})
    {:ok, answered} = Pipeline.answer_question(system_scope(), question, "Postgres")

    assert {:ok, %Question{status: :answered, answer: "Sqlite"}} =
             Pipeline.answer_question(system_scope(), answered, "Sqlite")
  end

  test "a dismissed question can be answered instead", %{run: run} do
    question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})
    {:ok, dismissed} = Pipeline.dismiss_question(question)

    assert {:ok, %Question{status: :answered, answer: "Postgres"}} =
             Pipeline.answer_question(system_scope(), dismissed, "Postgres")
  end

  test "a sent round cannot be changed", %{run: run} do
    question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})
    {:ok, _answered} = Pipeline.answer_question(system_scope(), question, "Postgres")

    {:ok, :sent, %Run{}} = Pipeline.send_answers(system_scope(), Repo.reload!(run))
    assert_receive {:resumed, _run_id}

    assert {:error, :already_sent} = Pipeline.answer_question(system_scope(), Repo.reload!(question), "Sqlite")
    assert %Question{answer: "Postgres"} = Repo.reload!(question)
  end

  test "the replacement is what goes back", %{run: run} do
    question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})
    {:ok, answered} = Pipeline.answer_question(system_scope(), question, "Postgres")
    {:ok, _replaced} = Pipeline.answer_question(system_scope(), answered, "Sqlite")

    {:ok, :sent, %Run{}} = Pipeline.send_answers(system_scope(), Repo.reload!(run))
    assert_receive {:resumed, _run_id}

    lines = run |> Pipeline.list_run_events() |> Enum.map_join("\n", & &1.line)
    assert lines =~ "The answer is: Sqlite"
    refute lines =~ "Postgres"
  end

  test "a round with nothing answered is not sent", %{run: run} do
    first = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})
    second = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Behind a flag?"})
    {:ok, _dismissed} = Pipeline.dismiss_question(first)
    {:ok, _dismissed} = Pipeline.dismiss_question(second)

    assert {:error, :nothing_answered} = Pipeline.send_answers(system_scope(), Repo.reload!(run))

    refute Repo.reload!(first).delivered_at
    refute Repo.reload!(second).delivered_at
    assert Pipeline.list_run_events(run) == []
  end

  test "the round goes back as one message once nothing is pending", %{run: run} do
    first = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})
    second = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Behind a flag?"})

    {:ok, _answered} = Pipeline.answer_question(system_scope(), first, "Postgres")
    {:ok, _dismissed} = Pipeline.dismiss_question(second)

    assert {:ok, :sent, %Run{}} = Pipeline.send_answers(system_scope(), Repo.reload!(run))
    assert_receive {:resumed, _run_id}

    assert %Question{delivered_at: %DateTime{}} = Repo.reload!(first)
    assert %Question{delivered_at: %DateTime{}} = Repo.reload!(second)

    lines = run |> Pipeline.list_run_events() |> Enum.map_join("\n", & &1.line)
    assert lines =~ "Which database?"
    assert lines =~ "The answer is: Postgres"
    assert lines =~ "Dismissed without an answer"
  end

  test "nothing goes back while something is still pending", %{run: run} do
    first = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})
    Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Behind a flag?"})

    {:ok, _answered} = Pipeline.answer_question(system_scope(), first, "Postgres")

    assert {:error, :questions_pending} = Pipeline.send_answers(system_scope(), Repo.reload!(run))
    refute Repo.reload!(first).delivered_at
  end

  test "a run with no round to hand back sends nothing", %{run: run} do
    assert {:error, :nothing_to_send} = Pipeline.send_answers(system_scope(), Repo.reload!(run))
  end

  test "a single answer reads as one question asked", %{run: run} do
    only = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})
    {:ok, _answered} = Pipeline.answer_question(system_scope(), only, "Postgres")

    assert {:ok, :sent, %Run{}} = Pipeline.send_answers(system_scope(), Repo.reload!(run))
    assert_receive {:resumed, _run_id}

    lines = run |> Pipeline.list_run_events() |> Enum.map_join("\n", & &1.line)
    assert lines =~ "You asked: Which database?"
    refute lines =~ "questions. Answers, in order"
  end

  test "records who answered, and a person's answer is no longer Rail's", %{run: run} do
    id = System.unique_integer([:positive])

    {:ok, %{id: user_id} = user} =
      Rail.Users.register_oauth_user(%{
        github_id: "ans-u-#{id}",
        login: "dana-#{id}",
        name: "Dana",
        email: "dana-#{id}@ans.example"
      })

    question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})

    {:ok, by_rail} =
      question |> Question.changeset(%{answer: "Postgres", status: :answered, answered_by_rail: true}) |> Repo.update()

    assert {:ok, %Question{answer: "MySQL", answered_by_id: ^user_id, answered_by_rail: false}} =
             Pipeline.answer_question(Rail.Scope.for_user(user), by_rail, "MySQL")
  end

  test "saving the answer a question already holds leaves it as it is, and Rail's answer Rail's", %{run: run} do
    {:ok, user} =
      Rail.Users.register_oauth_user(%{
        github_id: "ans-same",
        login: "dana-same",
        name: "Dana",
        email: "dana-same@ans.example"
      })

    question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})

    {:ok, %Question{updated_at: updated_at} = by_rail} =
      question |> Question.changeset(%{answer: "Postgres", status: :answered, answered_by_rail: true}) |> Repo.update()

    assert {:ok, %Question{answer: "Postgres", answered_by_rail: true, answered_by_id: nil}} =
             Pipeline.answer_question(Rail.Scope.for_user(user), by_rail, " Postgres ")

    assert %Question{answered_by_rail: true, answered_by_id: nil, updated_at: ^updated_at} = Repo.reload!(question)
  end
end
