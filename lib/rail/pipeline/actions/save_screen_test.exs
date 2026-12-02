defmodule Rail.Pipeline.Actions.SaveScreenTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Pipeline.Workers.DeleteObjects
  alias Rail.Storage.Clients.ObjectStorage

  setup %{project: project} do
    task = learnings_task(project, "SSC-1", :review)
    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: worktree})
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task.id}")
    head = String.duplicate("a", 40)
    stub(Git, :branch_fingerprint, fn _checkout_path -> %{head_sha: head, dirty_digest: "clean"} end)

    %{task: task, head: head}
  end

  test "keeps the picture in the bucket and the shot against HEAD's commit, and tells the open page", %{
    task: %{id: task_id, checkout_path: worktree} = task,
    head: head
  } do
    expect(Git, :branch_fingerprint, fn %{checkout_path: ^worktree} -> %{head_sha: head, dirty_digest: "clean"} end)
    file = "screens/toolbar/1760000000000000.jpg"
    path = "/rail_bucket/tasks/#{task_id}/qa/#{file}"

    Req.Test.expect(ObjectStorage, fn %{method: "PUT", request_path: ^path} = conn ->
      assert {:ok, "jpeg bytes", _conn} = Plug.Conn.read_body(conn)
      assert ["image/jpeg"] = Plug.Conn.get_req_header(conn, "content-type")
      Plug.Conn.send_resp(conn, 200, "")
    end)

    assert {:ok,
            %Screen{
              key: "toolbar",
              label: "Toolbar at 1280px",
              commit: ^head,
              browser: "explorer-2",
              platform: :web,
              taken_at: %DateTime{}
            }} =
             Pipeline.save_screen(task, %{
               key: "toolbar",
               label: "Toolbar at 1280px",
               file: file,
               picture: "jpeg bytes",
               browser: "explorer-2"
             })

    assert [%Screen{key: "toolbar", file: ^file, commit: ^head}] = Pipeline.list_screens(task)
    assert_received {:output_saved, ^task_id}
  end

  test "stamps the shot with the task's current round, or 0 before it has one", %{task: task} do
    Req.Test.expect(ObjectStorage, 2, &Plug.Conn.send_resp(&1, 200, ""))
    file = "screens/toolbar/1.jpg"
    attrs = %{key: "toolbar", label: "Toolbar", file: file, picture: "jpeg"}
    assert {:ok, %Screen{round: 0}} = Pipeline.save_screen(task, attrs)

    Repo.insert!(%Round{task_id: task.id, number: 1})
    Repo.insert!(%Round{task_id: task.id, number: 2})

    assert {:ok, %Screen{round: 2}} = Pipeline.save_screen(task, attrs)
    assert [%Screen{round: 2}] = Pipeline.list_screens(task)
  end

  test "a retake replaces the state's shot and queues its earlier picture's delete, leaving other states alone", %{
    task: task
  } do
    Req.Test.expect(ObjectStorage, 4, &Plug.Conn.send_resp(&1, 200, ""))

    for {key, stamp} <- [{"toolbar", "1"}, {"file-list", "1"}, {"toolbar", "2"}] do
      {:ok, _shot} =
        Pipeline.save_screen(task, %{key: key, label: key, file: "screens/#{key}/#{stamp}.jpg", picture: "jpeg"})
    end

    {:ok, _shot} =
      Pipeline.save_screen(task, %{key: "toolbar", label: "Toolbar", file: "screens/toolbar/2.jpg", picture: "jpeg"})

    assert [%Screen{key: "file-list", file: "screens/file-list/1.jpg"}, %Screen{key: "toolbar", label: "Toolbar"}] =
             Pipeline.list_screens(task)

    earlier = "tasks/#{task.id}/qa/screens/toolbar/1.jpg"
    assert [%Oban.Job{args: %{"prefixes" => [^earlier]}}] = all_enqueued(worker: DeleteObjects)
  end

  test "an iOS shot is kept on iOS's screens", %{task: task} do
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))
    file = "ios/screens/ios-toolbar/1.jpg"

    assert {:ok, %Screen{platform: :ios}} =
             Pipeline.save_screen(task, %{
               key: "ios-toolbar",
               label: "Toolbar",
               file: file,
               picture: "jpeg",
               platform: :ios
             })

    assert [] = Pipeline.list_screens(task)
    assert [%Screen{file: ^file}] = Pipeline.list_screens(task, platform: :ios)
  end

  test "a bucket that refuses the picture saves no shot", %{task: task} do
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 503, "down"))

    assert {:error, {:storage_error, 503, "down"}} =
             Pipeline.save_screen(task, %{
               key: "toolbar",
               label: "Toolbar",
               file: "screens/toolbar/1.jpg",
               picture: "jpeg"
             })

    assert [] = Pipeline.list_screens(task)
  end

  test "a task whose checkout is cleaned up records a shot on no commit", %{task: task} do
    task = %{task | cleaned_up_at: DateTime.utc_now()}
    reject(Git, :branch_fingerprint, 1)
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

    assert {:ok, %Screen{commit: nil}} =
             Pipeline.save_screen(task, %{
               key: "toolbar",
               label: "Toolbar",
               file: "screens/toolbar/1.jpg",
               picture: "jpeg"
             })
  end
end
