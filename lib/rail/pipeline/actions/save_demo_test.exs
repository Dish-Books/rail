defmodule Rail.Pipeline.Actions.SaveDemoTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Workers.EncodeDemo
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Save Demo"})

    {:ok, task} = Pipeline.create_task(issue, :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task.id}")

    %{task: task}
  end

  test "a write-up is kept where read_demo reads it, and broadcast", %{task: %{id: task_id} = task} do
    assert {:ok, %Demo{title: "Rounds of comments", commit: nil, platform: :web}} =
             Pipeline.save_demo(task, %{"title" => " Rounds of comments ", "summary" => "Comments go as one round."})

    assert %Demo{title: "Rounds of comments", summary: "Comments go as one round.", not_shown: nil} =
             Pipeline.read_demo(task)

    assert_received {:output_saved, ^task_id}
  end

  test "a write-up says the commit it was saved on", %{task: task} do
    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: worktree})
    head_sha = String.duplicate("a", 40)
    expect(Git, :branch_fingerprint, fn %{checkout_path: ^worktree} -> %{head_sha: head_sha, dirty_digest: "clean"} end)

    assert {:ok, %Demo{commit: ^head_sha}} =
             Pipeline.save_demo(task, %{"title" => "Rounds of comments", "summary" => "Comments go as one round."})

    assert %Demo{commit: ^head_sha} = Pipeline.read_demo(task)
  end

  test "saving stops the recording and queues its encode", %{task: %{id: task_id} = task} do
    expect(Tools, :stop_browser_recording, fn %{id: ^task_id} -> nil end)

    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters."})
    assert_enqueued(worker: EncodeDemo, args: %{task_id: task_id, platform: :web})
  end

  test "a write-up saved over a take already encoded queues no encode", %{task: %{id: task_id} = task} do
    Repo.insert!(%Demo{task_id: task_id, video: "tasks/#{task_id}/demo/web/demo.webm"})
    expect(Tools, :stop_browser_recording, fn %{id: ^task_id} -> nil end)

    assert {:ok, %Demo{video: "tasks/" <> _key}} =
             Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters by vendor."})

    refute_enqueued(worker: EncodeDemo)
  end

  test "a new take queues its encode over one already encoded", %{task: %{id: task_id} = task} do
    Repo.insert!(%Demo{task_id: task_id, video: "tasks/#{task_id}/demo/web/demo.webm"})
    frames = Path.join([task.scratch_path, "demo", "frames"])
    expect(Tools, :stop_browser_recording, fn %{id: ^task_id} -> frames end)

    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters by vendor."})
    assert_enqueued(worker: EncodeDemo, args: %{task_id: task_id})
  end

  test "a write-up saved again queues no second encode", %{task: %{id: task_id} = task} do
    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters."})
    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters by vendor."})

    assert [%Oban.Job{args: %{"task_id" => ^task_id}}] = all_enqueued(worker: EncodeDemo)
    assert %Demo{summary: "It filters by vendor."} = Pipeline.read_demo(task)
  end

  test "a write-up with no summary is refused", %{task: task} do
    reject(&Tools.stop_browser_recording/1)

    assert {:error, changeset} = Pipeline.save_demo(task, %{"title" => "Rounds of comments", "summary" => "  "})
    assert %{summary: ["can't be blank"]} = errors_on(changeset)
    assert Pipeline.read_demo(task) == nil
    refute_enqueued(worker: EncodeDemo)
  end

  test "on iOS saving stops the simulator's recording, brings it in as frames and queues its own encode", %{
    task: %{id: task_id} = task
  } do
    ios = %OsProcess{platform: :ios, task_id: task_id}
    folder = Path.join([task.scratch_path, "demo", "ios"])
    video = Path.join(folder, "take.mp4")
    {:ok, _demo} = Pipeline.start_demo_take(task, :ios, DateTime.utc_now())
    reject(&Tools.stop_browser_recording/1)
    expect(Tools, :run_device, fn ^ios, "record-stop", [file: ^video] -> {:ok, ""} end)
    expect(Tools, :fetch_scratch_file, fn %{id: ^task_id}, ^video, [platform: :ios] -> :ok end)
    expect(Tools, :extract_recording_frames, fn ^video, ^folder -> :ok end)

    assert {:ok, %Demo{title: "Bills", platform: :ios, take_started_at: nil}} =
             Pipeline.save_demo(task, %{"title" => "Bills", "summary" => "On the phone."}, ios)

    assert %Demo{title: "Bills"} = Pipeline.read_demo(task, :ios)
    assert Pipeline.read_demo(task) == nil
    assert %Demo{take_started_at: nil} = Pipeline.get_demo(task, :ios)
    assert_enqueued(worker: EncodeDemo, args: %{task_id: task_id, platform: :ios})
  end

  test "a device take that was lost, or never started, leaves no frames and still queues the encode", %{
    task: %{id: task_id} = task
  } do
    android = %OsProcess{platform: :android, task_id: task_id}
    {:ok, _demo} = Pipeline.start_demo_take(task, :android, DateTime.utc_now())
    expect(Tools, :run_device, fn ^android, "record-stop", _opts -> {:error, {:failed, "no device"}} end)
    reject(&Tools.extract_recording_frames/2)

    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Bills", "summary" => "On Android."}, android)
    assert %Demo{take_started_at: nil} = Pipeline.get_demo(task, :android)
    assert_enqueued(worker: EncodeDemo, args: %{task_id: task_id, platform: :android})

    reject(&Tools.run_device/3)
    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Bills", "summary" => "Again."}, android)
  end
end
