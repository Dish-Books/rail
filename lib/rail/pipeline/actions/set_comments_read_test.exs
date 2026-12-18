defmodule Rail.Pipeline.Actions.SetCommentsReadTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.CommentRead
  alias Rail.Roles
  alias Rail.Users

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)

    task = learnings_task(project, "SCR-1", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :review_lead)

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        conversation_id: "sess_scr_lead",
        started_at: DateTime.utc_now()
      })

    {:ok, ada} =
      Users.register_oauth_user(%{github_id: "gh_scr_ada", login: "ada-scr", name: "Ada", email: "ada-scr@example.com"})

    {:ok, grace} =
      Users.register_oauth_user(%{github_id: "gh_scr_grace", login: "grace-scr", email: "grace-scr@example.com"})

    {:ok, tom} = Users.register_oauth_user(%{github_id: "gh_scr_tom", login: "tom-scr", email: "tom-scr@example.com"})

    %{task: task, run: run, ada: user_scope(user: ada), grace: user_scope(user: grace), tom: tom}
  end

  test "setting the same comments read twice adds nothing the second time, and unread takes only the reader's marks",
       %{task: task, run: run, ada: ada, grace: grace, tom: tom} do
    [%{id: first}, %{id: second}] =
      Pipeline.append_run_events(run.id, nil, ["[human:#{tom.id}] One.", "[human:#{tom.id}] Two."])

    assert {:ok, 2} = Pipeline.set_comments_read(ada, task, [first, second, first], true)
    assert {:ok, 0} = Pipeline.set_comments_read(ada, task, [first, second], true)
    assert {:ok, 1} = Pipeline.set_comments_read(grace, task, [first], true)

    assert {:ok, 1} = Pipeline.set_comments_read(ada, task, [first], false)
    assert {:ok, 0} = Pipeline.set_comments_read(ada, task, [first], false)

    assert Enum.sort([{ada.user.id, second}, {grace.user.id, first}]) ==
             Repo.all(from r in CommentRead, order_by: [r.user_id, r.comment_id], select: {r.user_id, r.comment_id})
  end

  test "marking what the page held leaves a comment sent afterwards unread", %{task: task, run: run, ada: ada, tom: tom} do
    [%{id: held}] = Pipeline.append_run_events(run.id, nil, ["[human:#{tom.id}] Held."])
    {:ok, 1} = Pipeline.set_comments_read(ada, task, [held], true)
    [%{id: later}] = Pipeline.append_run_events(run.id, nil, ["[human:#{tom.id}] Later."])

    assert [%{id: ^held, unread: false}, %{id: ^later, unread: true}] = Pipeline.list_comments(ada, task)
  end

  test "only the acting person's tabs on the task are told", %{task: %{id: task_id} = task, ada: ada, grace: grace} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "comment_reads:#{task_id}:#{ada.user.id}")
    Phoenix.PubSub.subscribe(Rail.PubSub, "comment_reads:#{task_id}:#{grace.user.id}")

    {:ok, 1} = Pipeline.set_comments_read(ada, task, ["rev_x"], true)
    assert_receive {:comment_reads_changed, ^task_id}
    {:ok, 1} = Pipeline.set_comments_read(ada, task, ["rev_x"], false)
    assert_receive {:comment_reads_changed, ^task_id}
    refute_receive {:comment_reads_changed, _task_id}, 50
  end
end
