defmodule Rail.Pipeline.Actions.SendAnswersTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Learnings.Schemas.Observation
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.TaskAttachment
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :get_or_create_checkout, fn _project, task -> {:ok, task.checkout_path} end)

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)
    task = learnings_task(project, "SNA-1")

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :blocked_on_input,
        conversation_id: "sess_sna",
        started_at: DateTime.utc_now()
      })

    test_pid = self()

    stub(Tools, :start_os_process, fn spawned, _argv ->
      send(test_pid, {:resumed, spawned.id})
      {:ok, %OsProcess{run: spawned}}
    end)

    %{task: task, run: Repo.preload(run, task: :issue)}
  end

  test "a person's answers are learned once the round goes out, as they stood then, and Rail's are not", %{
    task: task,
    run: run
  } do
    %{id: first_id} = first = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})
    second = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Behind a flag?"})
    {:ok, _first} = Pipeline.answer_question(system_scope(), first, "MySQL")
    {:ok, _changed} = Pipeline.answer_question(system_scope(), Repo.reload!(first), "Postgres")

    {:ok, _by_rail} =
      second |> Question.changeset(%{answer: "Yes.", status: :answered, answered_by_rail: true}) |> Repo.update()

    assert [] = Repo.all(from o in Observation, where: o.task_id == ^task.id)
    assert {:ok, :sent, _run} = Pipeline.send_answers(system_scope(), Repo.reload!(run))
    assert_receive {:resumed, _run_id}

    assert [
             %Observation{
               source_kind: :answer,
               source_id: ^first_id,
               excerpt: "Postgres",
               learning: %Learning{
                 status: :provisional,
                 kind: :decision,
                 rule: ~s(When asked "Which database?": Postgres)
               }
             }
           ] =
             Repo.all(from o in Observation, where: o.task_id == ^task.id, preload: :learning)
  end

  test "an answer's pictures go with the round, named in its answer, and pictures alone teach nothing", %{
    task: task,
    run: run
  } do
    bucket = stub_bucket()
    first = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which layout?"})
    second = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which colour?"})

    {:ok, %Question{images: [mock]}} =
      Pipeline.answer_question(system_scope(), first, "", images: [%{name: "m.png", data: "M"}])

    {:ok, %Question{images: [swatch]}} =
      Pipeline.answer_question(system_scope(), second, "Blue", images: [%{name: "s.jpg", data: "S"}])

    assert {:ok, :sent, _run} = Pipeline.send_answers(system_scope(), Repo.reload!(run))
    assert_receive {:resumed, _run_id}

    lines = run |> Pipeline.list_run_events() |> Enum.map(& &1.line)
    assert "[human]    The answer is in the picture #{mock}, attached below." in lines
    assert "[human]    With the picture #{swatch}, attached below." in lines
    assert Enum.take(lines, -2) == ["[human-image] #{mock}", "[human-image] #{swatch}"]

    assert %{
             TaskAttachment.object_key(task.id, mock) => {"image/png", "M"},
             TaskAttachment.object_key(task.id, swatch) => {"image/jpeg", "S"}
           } == bucket_objects(bucket)

    assert [%Observation{excerpt: "Blue"}] = Repo.all(from o in Observation, where: o.task_id == ^task.id)

    questions = Repo.all(from q in Question, where: q.run_id == ^run.id)

    message =
      Enum.map_join(
        Enum.filter(lines, &String.starts_with?(&1, "[human] ")),
        "\n",
        &String.replace_prefix(&1, "[human] ", "")
      )

    assert [%{question: %Question{images: [^mock]}}, %{question: %Question{images: [^swatch]}}] =
             Question.parse_answers_message(message, questions)
  end

  test "a round that cannot go out learns nothing", %{task: task, run: run} do
    question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database?"})
    {:ok, _answered} = Pipeline.answer_question(system_scope(), question, "Postgres")
    {:ok, run} = Pipeline.update_run(Repo.reload!(run), %{status: :finished})
    Repo.update_all(from(r in Rail.Pipeline.Schemas.Run, where: r.id == ^run.id), set: [conversation_id: nil])

    assert {:error, :chat_unavailable} = Pipeline.send_answers(system_scope(), Repo.reload!(run))
    assert [] = Repo.all(from o in Observation, where: o.task_id == ^task.id)
  end

  describe "answers Rail took from past answers" do
    setup %{project: project} do
      id = System.unique_integer([:positive])

      {:ok, dana} =
        Rail.Users.register_oauth_user(%{
          github_id: "sna-1-#{id}",
          login: "dana-#{id}",
          name: "Dana",
          email: "dana-#{id}@sna.example"
        })

      earlier = learnings_task(project, "SNA-0")
      past = %Question{id: "qst_sna_past", prompt: "Which database?", answer: "Postgres.", status: :answered}
      {:ok, [rule]} = Rail.Learnings.record_corrections(earlier, [%{past | answered_by_id: dana.id}])
      %Observation{inserted_at: at} = Repo.get_by!(Observation, source_id: "qst_sna_past")

      %{rule: rule, cited: "Answered by Rail from Dana's answer on SNA-0, #{Calendar.strftime(at, "%b %-d")}"}
    end

    test "a round Rail answered whole is sent as Rail's, citing whose answer it was", %{
      run: run,
      rule: rule,
      cited: cited
    } do
      question = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database to use?"})

      {:ok, _by_rail} =
        question
        |> Question.changeset(%{
          answer: rule.rule,
          status: :answered,
          answered_by_rail: true,
          suggested_learning_id: rule.id
        })
        |> Repo.update()

      assert {:ok, :sent, _run} = Pipeline.send_answers(system_scope(), Repo.reload!(run))
      assert_receive {:resumed, _run_id}

      lines = run |> Pipeline.list_run_events() |> Enum.map(& &1.line)
      assert "[answered from past answers] #{cited}: #{rule.rule}" in lines
      refute Enum.any?(lines, &String.starts_with?(&1, "[human]"))
    end

    test "in a round a person also answered, Rail's answer is cited inside the person's message", %{
      run: run,
      rule: rule,
      cited: cited
    } do
      first = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which database to use?"})
      second = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Behind a flag?"})
      third = Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Which cache?"})

      {:ok, _by_rail} =
        first
        |> Question.changeset(%{
          answer: rule.rule,
          status: :answered,
          answered_by_rail: true,
          suggested_learning_id: rule.id
        })
        |> Repo.update()

      {:ok, _by_rail} =
        third |> Question.changeset(%{answer: "None.", status: :answered, answered_by_rail: true}) |> Repo.update()

      {:ok, _answered} = Pipeline.answer_question(system_scope(), second, "Yes")
      assert {:ok, :sent, _run} = Pipeline.send_answers(system_scope(), Repo.reload!(run))
      assert_receive {:resumed, _run_id}

      lines = run |> Pipeline.list_run_events() |> Enum.map(& &1.line)
      assert "[human]    #{cited}: #{rule.rule}" in lines
      assert "[human]    The answer is: Yes" in lines
      assert "[human]    Answered by Rail from a past answer: None." in lines
    end
  end
end
