defmodule Rail.Pipeline.Actions.CreateScreenCommentTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.ScreenComment
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Roles
  alias Rail.Users

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)

    task = learnings_task(project, "CSC-1", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    Req.Test.stub(Rail.Storage.Clients.ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

    {:ok, _shot} =
      Pipeline.save_screen(task, %{key: "file-list", label: "File list", file: "screens/file-list/1.jpg", picture: "jpeg"})

    {:ok, %{id: user_id} = ada} =
      Users.register_oauth_user(%{
        github_id: "gh_csc_ada",
        login: "ada-create-screen-comment",
        email: "ada-create-screen-comment@example.com"
      })

    %{task: task, ada: user_scope(user: ada), user_id: user_id}
  end

  test "saves the comment on a listed state against its shot, for its author", %{
    task: %{id: task_id} = task,
    ada: ada,
    user_id: user_id
  } do
    assert {:ok,
            %ScreenComment{
              task_id: ^task_id,
              user_id: ^user_id,
              key: "file-list",
              label: "File list",
              commit: nil,
              body: "Fold the count.",
              status: :unsent
            }} =
             Pipeline.create_screen_comment(ada, task, %{
               "key" => "file-list",
               "body" => " Fold the count. ",
               "label" => "Forged",
               "commit" => "abc1234",
               "status" => "sent"
             })
  end

  test "takes a teammate's ready mark off the task, and leaves an unmarked one alone", %{task: task, ada: ada} do
    {:ok, %Task{id: task_id} = task} =
      Pipeline.update_task(task, %{stage: :finalize, marked_ready_at: DateTime.utc_now()})

    Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")

    assert {:ok, %ScreenComment{}} =
             Pipeline.create_screen_comment(ada, task, %{"key" => "file-list", "body" => "Fold it."})

    assert %Task{marked_ready_at: nil, marked_ready_by_id: nil} = Repo.reload!(task)
    assert_receive {:pipeline_changed, ^task_id}

    assert {:ok, %ScreenComment{}} =
             Pipeline.create_screen_comment(ada, task, %{"key" => "file-list", "body" => "And this."})

    refute_receive {:pipeline_changed, ^task_id}
  end

  test "takes a comment after the review is finished, at Finalize and after the merge", %{
    project: project,
    task: task,
    ada: ada
  } do
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :review_lead)

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :finished, started_at: DateTime.utc_now()})

    {:ok, _pass} = Pipeline.save_review(task)
    {:ok, _finished} = Pipeline.start_fix_round(system_scope(), run)

    assert [%{finished_at: %DateTime{}}] = Pipeline.read_review(task)
    assert %Task{stage: :finalize} = finalizing = Repo.reload!(task)
    assert {:ok, %ScreenComment{}} = Pipeline.create_screen_comment(ada, task, %{"key" => "file-list", "body" => "Hi."})

    {:ok, _merged} = Pipeline.update_task(finalizing, %{stage: :merged})
    assert {:ok, %ScreenComment{}} = Pipeline.create_screen_comment(ada, task, %{"key" => "file-list", "body" => "Hi."})
  end

  test "refuses a state that is not listed, a task back before Review, and a cleaned-up task", %{task: task, ada: ada} do
    attrs = %{"key" => "file-list", "body" => "Fold it."}

    assert {:error, :not_found} = Pipeline.create_screen_comment(ada, task, %{attrs | "key" => "toolbar"})
    assert {:error, %Ecto.Changeset{}} = Pipeline.create_screen_comment(ada, task, %{attrs | "body" => " "})

    {:ok, engineering} = Pipeline.update_task(task, %{stage: :engineer})
    assert {:error, {:invalid_stage, :engineer}} = Pipeline.create_screen_comment(ada, task, attrs)

    {:ok, _cleaned} = Pipeline.update_task(engineering, %{stage: :finalize, cleaned_up_at: DateTime.utc_now()})
    assert {:error, :cleaned_up} = Pipeline.create_screen_comment(ada, task, attrs)
    assert Repo.all(ScreenComment) == []
  end

  test "tells the author's pages on the task, and nobody else's", %{task: %{id: task_id} = task, ada: ada} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "screen_comments:#{task_id}:#{ada.user.id}")
    Phoenix.PubSub.subscribe(Rail.PubSub, "screen_comments:#{task_id}:usr_someone_else")

    {:ok, _saved} = Pipeline.create_screen_comment(ada, task, %{"key" => "file-list", "body" => "Fold it."})

    assert_received {:screen_comments_changed, ^task_id}
    refute_received {:screen_comments_changed, _task_id}
  end

  test "a comment can be pictures alone, kept in the bucket for the task's agents", %{task: task, ada: ada} do
    bucket = stub_bucket()

    assert {:ok, %ScreenComment{body: "", images: [file]}} =
             Pipeline.create_screen_comment(ada, task, %{"key" => "file-list", "body" => ""}, [
               %{name: "fix.png", data: "PNG"}
             ])

    assert file =~ ~r/\A[0-9a-f-]{36}\.png\z/
    assert bucket_objects(bucket) == %{"tasks/#{task.id}/attachments/#{file}" => {"image/png", "PNG"}}
  end
end
