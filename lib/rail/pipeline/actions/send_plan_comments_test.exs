defmodule Rail.Pipeline.Actions.SendPlanCommentsTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Issues.Schemas.IssueStage
  alias Rail.Learnings.Schemas.Observation
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users

  @plan """
  ## Implementation plan

  ### Approach

  - Group by project.

  ### Decisions

  - Decision: one module changes.

  ### Changes

  #### `lib/rail.ex`

  Groups.

  Why: it is where the change goes.

  ```elixir sketch
  def go, do: :ok
  ```

  ### Acceptance criteria

  - 1: `lib/rail.ex`

  ### Verification

  - `lib/rail_test.exs`: covers it.
  """

  @line %{element_kind: :list_item, element_label: "Item 1", element_occurrence: 1, element_text: "Group by project."}

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :get_or_create_worktree, fn _project, task -> {:ok, task.worktree_path} end)
    test_pid = self()

    # A message to an idle Plan resumes it in the background, which each test that sends one waits for, so it never
    # outlives the test's stubs.
    stub(Tools, :start_os_process, fn spawned, _argv ->
      send(test_pid, {:resumed, spawned.id})
      {:ok, %OsProcess{run: spawned}}
    end)

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :plan)

    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Plan Comments"})
    {:ok, task} = Pipeline.create_task(issue, :plan)
    # Git is stubbed, so the worktree is only ever looked for: a plain directory stands in for it.
    worktree_path = Path.join(System.tmp_dir!(), "rail_spc_wt_#{System.unique_integer([:positive])}")
    Enum.each([worktree_path, worktree_path <> ".git"], &File.mkdir_p!/1)
    on_exit(fn -> File.rm_rf(worktree_path) end)
    {:ok, task} = Pipeline.update_task(task, %{worktree_path: worktree_path})
    dir = Path.join(task.scratch_path, "design")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    File.write!(
      Path.join(dir, "manifest.json"),
      ~s({"options": [{"key": "waiting-lanes", "title": "Lanes by what they wait on"}]})
    )

    File.write!(Path.join(dir, "picked"), "waiting-lanes")

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        stage_outcome: :done,
        conversation_id: "sess_send_plan_comment",
        started_at: DateTime.utc_now()
      })

    {:ok, ada} =
      Users.register_oauth_user(%{
        github_id: "gh_pclist_ada",
        login: "ada-send-plan-comments",
        email: "ada-send-plan-comments@example.com"
      })

    {:ok, grace} =
      Users.register_oauth_user(%{
        github_id: "gh_pclist_grace",
        login: "grace-send-plan-comments",
        email: "grace-send-plan-comments@example.com"
      })

    attrs = %{
      target: :design,
      option_key: "waiting-lanes",
      selector: "#group-by-project",
      element_text: "Group by project",
      element_tag: "label",
      capture: %{html: ~s(<label id="group-by-project">Group by project</label>), width: 160, height: 20},
      body: "Turn this on by default."
    }

    %{
      task: task,
      role: role,
      run: run,
      dir: dir,
      attrs: attrs,
      ada: user_scope(user: ada),
      grace: user_scope(user: grace)
    }
  end

  test "an idle Plan gets one message naming the pick and every unsent comment, and they leave the list", %{
    task: task,
    run: run,
    ada: ada,
    attrs: attrs
  } do
    {:ok, _first} = Pipeline.create_plan_comment(ada, run, attrs)

    {:ok, _second} =
      Pipeline.create_plan_comment(ada, run, %{
        attrs
        | selector: "#lane-needs-you > header:nth-child(1) > span:nth-child(1)",
          element_text: "",
          element_tag: "span",
          body: "Amber only past an hour."
      })

    assert {:ok, :sent, %Run{}} = Pipeline.send_plan_comments(ada, run)
    assert_receive {:resumed, _run_id}

    # The resume says what it sent along with the comments.
    {sent, [picked]} = run |> Pipeline.list_run_events() |> Enum.map(& &1.line) |> Enum.split(-1)
    assert picked == "[rail] Sent with the pick: Lanes by what they wait on (waiting-lanes)."

    assert sent ==
             Enum.map(
               String.split(
                 """
                 2 comments on the design

                 On Lanes by what they wait on (waiting-lanes):

                 1. `#group-by-project` "Group by project"
                 > Turn this on by default.

                 2. `#lane-needs-you > header:nth-child(1) > span:nth-child(1)` <span>
                 > Amber only past an hour.\
                 """,
                 "\n"
               ),
               &"[human:#{ada.user.id}] #{&1}"
             )

    assert Pipeline.list_plan_comments(ada, task) == []
  end

  test "a second Send finds nothing to send", %{run: run, ada: ada, attrs: attrs} do
    {:ok, _only} = Pipeline.create_plan_comment(ada, run, attrs)
    {:ok, :sent, _run} = Pipeline.send_plan_comments(ada, run)
    assert_receive {:resumed, _run_id}
    events = Pipeline.list_run_events(run)

    assert {:error, :nothing_to_send} = Pipeline.send_plan_comments(ada, run)
    assert Pipeline.list_run_events(run) == events
  end

  test "a working Plan gets the message queued", %{run: run, ada: ada, attrs: attrs} do
    {:ok, _only} = Pipeline.create_plan_comment(ada, run, attrs)
    {:ok, running} = Pipeline.update_run(run, %{status: :running})

    assert {:ok, :queued, %Run{pending_chat: "1 comment on the design" <> _rest}} =
             Pipeline.send_plan_comments(ada, running)
  end

  test "a queued round is learned from only once it goes out, and cancelling it puts its comments back", %{
    task: task,
    run: run,
    ada: ada,
    attrs: attrs
  } do
    {:ok, %{id: id}} = Pipeline.create_plan_comment(ada, run, attrs)
    {:ok, running} = Pipeline.update_run(run, %{status: :running})
    Phoenix.PubSub.subscribe(Rail.PubSub, "plan_comments:#{task.id}:#{ada.user.id}")

    assert {:ok, :queued, _run} = Pipeline.send_plan_comments(ada, running)
    assert Pipeline.list_plan_comments(ada, task) == []
    assert {:error, :nothing_to_send} = Pipeline.send_plan_comments(ada, running)
    assert [] = Repo.all(from o in Observation, where: o.task_id == ^task.id)

    assert {:ok, _stopped, nil} = Pipeline.stop_run(ada, running)

    assert [%PlanComment{id: ^id, status: :unsent}] = Pipeline.list_plan_comments(ada, task)
    assert [] = Repo.all(from o in Observation, where: o.task_id == ^task.id)
    assert_receive {:plan_comments_changed, _task_id}
  end

  test "cancelling hands back what was typed alongside a queued round, and only that", %{
    task: task,
    run: run,
    ada: ada,
    grace: grace,
    attrs: attrs
  } do
    {:ok, _adas} = Pipeline.create_plan_comment(ada, run, attrs)
    {:ok, _graces} = Pipeline.create_plan_comment(grace, run, %{attrs | body: "Grace's"})
    {:ok, running} = Pipeline.update_run(run, %{status: :running})
    {:ok, :queued, _run} = Pipeline.send_message(ada, running, "Before the comments.")
    {:ok, :queued, _run} = Pipeline.send_plan_comments(ada, running)
    {:ok, :queued, _run} = Pipeline.send_plan_comments(grace, running)
    {:ok, :queued, _run} = Pipeline.send_message(ada, running, "After them.")

    assert {:ok, _stopped, "Before the comments.\n\nAfter them."} = Pipeline.stop_run(ada, running)
    assert [%PlanComment{status: :unsent}] = Pipeline.list_plan_comments(ada, task)
    assert [%PlanComment{status: :unsent, body: "Grace's"}] = Pipeline.list_plan_comments(grace, task)
  end

  test "a queued round is learned from when the queued message goes out", %{
    task: %{id: task_id} = task,
    run: run,
    ada: ada,
    attrs: attrs
  } do
    {:ok, %{id: id}} = Pipeline.create_plan_comment(ada, run, attrs)
    {:ok, running} = Pipeline.update_run(run, %{status: :running})
    {:ok, :queued, _run} = Pipeline.send_plan_comments(ada, running)
    assert {:ok, :sent, _run} = Pipeline.stop_and_send_message(ada, running, async: false)

    assert %PlanComment{status: :sent} = Repo.get!(PlanComment, id)

    assert [%Observation{source_id: ^id, task_id: ^task_id}] =
             Repo.all(from o in Observation, where: o.task_id == ^task.id)

    assert Pipeline.list_plan_comments(ada, task) == []
  end

  test "with the task at Engineer the message goes to the Plan run and resumes it", %{
    task: task,
    run: %{id: run_id} = run,
    ada: ada,
    attrs: attrs
  } do
    {:ok, _only} = Pipeline.create_plan_comment(ada, run, attrs)
    {:ok, _task} = Pipeline.update_task(task, %{stage: :engineer})

    assert {:ok, :sent, %Run{id: ^run_id}} = Pipeline.send_plan_comments(ada, run)
    assert_receive {:resumed, ^run_id}
  end

  test "each sent comment becomes one provisional Design rule for Designer, and a removed one or a resend adds none", %{
    task: %{id: task_id} = task,
    run: run,
    ada: %{user: %{id: ada_id}} = ada,
    attrs: attrs
  } do
    {:ok, %{id: kept_id}} = Pipeline.create_plan_comment(ada, run, attrs)
    {:ok, removed} = Pipeline.create_plan_comment(ada, run, %{attrs | body: "Never mind."})
    {:ok, _removed} = Pipeline.delete_plan_comment(ada, removed)
    {:ok, :sent, _run} = Pipeline.send_plan_comments(ada, run)
    assert_receive {:resumed, _run_id}
    {:error, :nothing_to_send} = Pipeline.send_plan_comments(ada, run)

    assert [
             %Observation{
               source_kind: :design_comment,
               source_id: ^kept_id,
               actor_id: ^ada_id,
               task_id: ^task_id,
               capture: %{"html" => ~s(<label id="group-by-project">Group by project</label>), "width" => 160},
               learning: %{status: :provisional, kind: :design, roles: [:plan], rule: "Turn this on by default."}
             }
           ] = Repo.all(from o in Observation, where: o.task_id == ^task.id, preload: :learning)
  end

  test "a run that cannot be messaged keeps the comments unsent and learns nothing", %{
    task: task,
    run: run,
    ada: ada,
    attrs: attrs
  } do
    {:ok, %{id: id}} = Pipeline.create_plan_comment(ada, run, attrs)
    Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [conversation_id: nil])

    assert {:error, :chat_unavailable} = Pipeline.send_plan_comments(ada, Repo.reload!(run))
    assert [%PlanComment{id: ^id, status: :unsent}] = Pipeline.list_plan_comments(ada, task)
    assert [] = Repo.all(from o in Observation, where: o.task_id == ^task.id)
  end

  test "another person's unsent comments are neither sent, numbered nor learned from", %{
    task: task,
    run: run,
    ada: ada,
    grace: grace,
    attrs: attrs
  } do
    {:ok, _adas} = Pipeline.create_plan_comment(ada, run, %{attrs | body: "Ada's"})
    {:ok, %{id: graces_id}} = Pipeline.create_plan_comment(grace, run, %{attrs | body: "Grace's"})
    assert {:ok, :sent, %Run{}} = Pipeline.send_plan_comments(ada, run)
    assert_receive {:resumed, _run_id}

    lines = run |> Pipeline.list_run_events() |> Enum.map_join("\n", & &1.line)
    assert lines =~ "1 comment on the design"
    refute lines =~ "Grace's"
    assert [%PlanComment{id: ^graces_id, status: :unsent}] = Pipeline.list_plan_comments(grace, task)
    assert [%Observation{text: "Ada's"}] = Repo.all(from o in Observation, where: o.task_id == ^task.id)
  end

  test "only the author's tabs are told, and only once the comments are sent", %{
    task: %{id: task_id},
    run: run,
    ada: ada,
    grace: grace,
    attrs: attrs
  } do
    {:ok, _only} = Pipeline.create_plan_comment(ada, run, attrs)
    Phoenix.PubSub.subscribe(Rail.PubSub, "plan_comments:#{task_id}:#{ada.user.id}")
    Phoenix.PubSub.subscribe(Rail.PubSub, "plan_comments:#{task_id}:#{grace.user.id}")

    test_pid = self()

    stub(Tools, :start_os_process, fn spawned, _argv ->
      refute_received {:plan_comments_changed, _task_id}
      send(test_pid, {:resumed, spawned.id})
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, :sent, %Run{}} = Pipeline.send_plan_comments(ada, run)
    assert_receive {:resumed, _run_id}
    assert_receive {:plan_comments_changed, ^task_id}
    refute_receive {:plan_comments_changed, ^task_id}
  end

  test "one comment each on the design, the ticket and the plan go as one message, and become rules once delivered", %{
    task: task,
    run: run,
    ada: ada,
    attrs: attrs
  } do
    {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Lanes", description: "- Group by project."})
    {:ok, _plan} = Pipeline.save_plan(task, %{plan: @plan})
    {:ok, %{id: design_id}} = Pipeline.create_plan_comment(ada, run, attrs)
    {:ok, %{id: plan_id}} = Pipeline.create_plan_comment(ada, run, Map.merge(@line, %{target: :plan, body: "Why?"}))
    {:ok, %{id: ticket_id}} = Pipeline.create_plan_comment(ada, run, Map.merge(@line, %{target: :ticket, body: "Who?"}))
    assert {:ok, :sent, %Run{}} = Pipeline.send_plan_comments(ada, run)
    assert_receive {:resumed, _run_id}

    assert run |> Pipeline.list_run_events() |> Enum.map_join("\n", & &1.line) ==
             Enum.map_join(
               String.split(
                 """
                 3 comments on the design, the ticket and the plan

                 On Lanes by what they wait on (waiting-lanes):

                 1. `#group-by-project` "Group by project"
                 > Turn this on by default.

                 On the ticket:

                 2. Item 1
                 | Group by project.
                 > Who?

                 On the plan:

                 3. Item 1
                 | Group by project.
                 > Why?\
                 """,
                 "\n"
               ),
               "\n",
               &"[human:#{ada.user.id}] #{&1}"
             ) <> "\n[rail] Sent with the pick: Lanes by what they wait on (waiting-lanes)."

    assert [
             %Observation{source_id: ^design_id, source_kind: :design_comment},
             %Observation{
               source_id: ^plan_id,
               source_kind: :plan_comment,
               learning: %{status: :provisional, roles: [:plan], rule: "Why?"}
             },
             %Observation{
               source_id: ^ticket_id,
               source_kind: :ticket_comment,
               learning: %{status: :provisional, kind: :product, roles: [:plan], rule: "Who?"}
             }
           ] =
             from(o in Observation, where: o.task_id == ^task.id, preload: :learning)
             |> Repo.all()
             |> Enum.sort_by(&Enum.find_index([design_id, plan_id, ticket_id], fn id -> id == &1.source_id end))

    assert Pipeline.list_plan_comments(ada, task) == []
  end

  test "a queued round on the design and the ticket handed back is unsent again and cut out of the text whole", %{
    task: task,
    run: run,
    ada: ada,
    attrs: attrs
  } do
    {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Lanes", description: "- Group by project."})
    {:ok, _design} = Pipeline.create_plan_comment(ada, run, attrs)
    {:ok, _ticket} = Pipeline.create_plan_comment(ada, run, Map.merge(@line, %{target: :ticket, body: "Who?"}))
    {:ok, running} = Pipeline.update_run(run, %{status: :running})
    {:ok, :queued, _run} = Pipeline.send_message(ada, running, "Typed too.")
    {:ok, :queued, _run} = Pipeline.send_plan_comments(ada, running)

    assert {:ok, _stopped, "Typed too."} = Pipeline.stop_run(ada, running)

    assert [%PlanComment{target: :design, status: :unsent}, %PlanComment{target: :ticket, status: :unsent}] =
             Pipeline.list_plan_comments(ada, task)
  end

  test "a custom stage's Send goes to its own agent as one message, and its file's comments teach no rule", %{
    project: project,
    task: task,
    ada: ada
  } do
    stages = [%IssueStage{stage: :custom, name: "License check", prompt: "Check each license."}]

    Repo.preload(task, :issue).issue
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_embed(:stages, stages)
    |> Repo.update!()

    {:ok, task} = Pipeline.update_task(task, %{stage: :custom, custom_stage: "License check"})
    {:ok, _saved} = Pipeline.save_stage_output(task, %{markdown: "sweet_xml 0.7.5 is AGPL-3.0."})
    {:ok, role} = Roles.get_custom_stage_role(project.id, "License check")

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        conversation_id: "sess_send_custom_comments",
        started_at: DateTime.utc_now()
      })

    {:ok, _comment} =
      Pipeline.create_plan_comment(ada, run, %{
        target: :output,
        body: "Say to replace it with saxy.",
        element_kind: :paragraph,
        element_label: "Paragraph 1",
        element_occurrence: 1,
        element_text: "sweet_xml 0.7.5 is AGPL-3.0."
      })

    stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

    assert {:ok, :sent, %Run{}} = Pipeline.send_plan_comments(ada, run)

    assert [%{line: "[human:" <> _first}, %{line: _blank}, %{line: "[human:" <> on_output} | _rest] =
             Pipeline.list_run_events(run)

    assert on_output =~ "On the output:"
    assert [%PlanComment{status: :sent}] = Repo.all(PlanComment)
    assert [] = Repo.all(from o in Observation, where: o.task_id == ^task.id)
  end

  test "a comment's pictures are named in its part of the message and go along as attachments, in order", %{
    task: task,
    run: run,
    ada: ada,
    attrs: attrs
  } do
    {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Lanes", description: "- Group by project."})

    {:ok, %{images: [design_picture]}} =
      Pipeline.create_plan_comment(ada, run, attrs, [%{name: "lane.png", data: "lane"}])

    {:ok, %{id: ticket_id, images: [first, second]}} =
      Pipeline.create_plan_comment(ada, run, Map.merge(@line, %{target: :ticket, body: ""}), [
        %{name: "a.png", data: "a"},
        %{name: "b.jpg", data: "b"}
      ])

    assert {:ok, :sent, %Run{}} = Pipeline.send_plan_comments(ada, run)
    assert_receive {:resumed, _run_id}

    lines = run |> Pipeline.list_run_events() |> Enum.map(& &1.line)
    tag = "[human:#{ada.user.id}] "
    text = lines |> Enum.filter(&String.starts_with?(&1, tag)) |> Enum.map_join("\n", &String.replace_prefix(&1, tag, ""))

    assert text ==
             """
             2 comments on the design and the ticket

             On Lanes by what they wait on (waiting-lanes):

             1. `#group-by-project` "Group by project"
             > Turn this on by default.
             With the picture #{design_picture}, attached below.

             On the ticket:

             2. Item 1
             | Group by project.
             The comment is in the pictures #{first}, #{second}, attached below.\
             """

    image_tag = "[human-image:#{ada.user.id}] "

    assert for(line <- lines, String.starts_with?(line, image_tag), do: line) ==
             Enum.map([design_picture, first, second], &(image_tag <> &1))

    # Read back, the card shows each comment's pictures; a comment of pictures alone has no words and teaches no rule.
    assert %{sections: [%{comments: [design]}, %{comments: [ticket]}]} = PlanComment.parse_message(text)
    assert %{body: "Turn this on by default.", images: [^design_picture]} = design
    assert %{body: "", images: [^first, ^second], text: "Group by project."} = ticket
    refute Repo.exists?(from o in Observation, where: o.source_id == ^ticket_id)
  end

  test "a queued round with pictures handed back takes its picture lines with it", %{
    task: task,
    run: run,
    ada: ada,
    attrs: attrs
  } do
    {:ok, _design} = Pipeline.create_plan_comment(ada, run, attrs, [%{name: "lane.png", data: "lane"}])
    {:ok, running} = Pipeline.update_run(run, %{status: :running})
    {:ok, :queued, _run} = Pipeline.send_message(ada, running, "Typed too.")
    {:ok, :queued, queued} = Pipeline.send_plan_comments(ada, running)
    assert queued.pending_chat =~ "[Attached image, open it with Read: #{task.scratch_path}/attachments/"

    assert {:ok, _stopped, "Typed too."} = Pipeline.stop_run(ada, running)
    assert [%PlanComment{status: :unsent, images: [_picture]}] = Pipeline.list_plan_comments(ada, task)
  end
end
