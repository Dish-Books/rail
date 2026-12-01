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
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Save Demo"})
    {:ok, task} = Pipeline.create_task(issue, :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task.id}")

    %{task: Repo.preload(task, :issue)}
  end

  test "a write-up is written where read_demo reads it, and broadcast", %{task: %{id: task_id} = task} do
    assert {:ok, %Demo{title: "Rounds of comments", commit: nil}} =
             Pipeline.save_demo(task, %{"title" => "Rounds of comments", "summary" => "Comments go as one round."})

    assert %Demo{title: "Rounds of comments", summary: "Comments go as one round.", not_shown: nil} =
             Pipeline.read_demo(task)

    assert_received {:output_saved, ^task_id}
  end

  # The demo is of what is on the branch now, and the panel says which commit that was.
  test "a write-up says the commit it was saved on", %{task: task} do
    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: worktree})
    head_sha = String.duplicate("a", 40)
    expect(Git, :branch_fingerprint, fn %{checkout_path: ^worktree} -> %{head_sha: head_sha, dirty_digest: "clean"} end)

    assert {:ok, %Demo{commit: ^head_sha}} =
             Pipeline.save_demo(task, %{"title" => "Rounds of comments", "summary" => "Comments go as one round."})

    assert %Demo{commit: ^head_sha} = Pipeline.read_demo(Repo.preload(task, :issue))
  end

  # Saving is how the recorder says the take is over, so the encode starts then rather than when Review ends.
  test "saving stops the recording and queues its encode", %{task: %{id: task_id} = task} do
    expect(Tools, :stop_browser_recording, fn %{id: ^task_id} -> nil end)

    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters."})
    assert_enqueued(worker: EncodeDemo, args: %{task_id: task_id})
  end

  # The encode publishes it on the issue, so a take already encoded is posted again only when there is a new one.
  test "a write-up saved over a take already encoded queues no encode", %{task: %{id: task_id} = task} do
    File.mkdir_p!(Path.join(task.scratch_path, "demo"))
    File.write!(Path.join([task.scratch_path, "demo", "demo.webm"]), "webm bytes")
    expect(Tools, :stop_browser_recording, fn %{id: ^task_id} -> nil end)

    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters by vendor."})
    refute_enqueued(worker: EncodeDemo)
  end

  test "a new take queues its encode over one already encoded", %{task: %{id: task_id} = task} do
    File.mkdir_p!(Path.join(task.scratch_path, "demo"))
    File.write!(Path.join([task.scratch_path, "demo", "demo.webm"]), "webm bytes")
    frames = Path.join([task.scratch_path, "demo", "frames"])
    expect(Tools, :stop_browser_recording, fn %{id: ^task_id} -> frames end)

    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters by vendor."})
    assert_enqueued(worker: EncodeDemo, args: %{task_id: task_id})
  end

  test "a write-up saved again queues no second encode", %{task: %{id: task_id} = task} do
    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters."})
    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Filters", "summary" => "It filters by vendor."})

    assert [%Oban.Job{args: %{"task_id" => ^task_id}}] = all_enqueued(worker: EncodeDemo)
  end

  test "a write-up with no summary is refused", %{task: task} do
    reject(&Tools.stop_browser_recording/1)

    assert {:error, changeset} = Pipeline.save_demo(task, %{"title" => "Rounds of comments"})
    assert %{summary: ["can't be blank"]} = errors_on(changeset)
    assert Pipeline.read_demo(task) == nil
    refute_enqueued(worker: EncodeDemo)
  end

  # A device's take comes in as frames beside its captions, so the same encode makes its video.
  test "on iOS saving stops the simulator's recording, brings it in as frames and queues its own encode", %{
    task: %{id: task_id} = task
  } do
    ios = %OsProcess{platform: :ios, task_id: task_id}
    folder = Path.join([task.scratch_path, "demo", "ios"])
    video = Path.join(folder, "take.mp4")
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "take.json"), ~s({"started_ms": 1}))
    reject(&Tools.stop_browser_recording/1)
    expect(Tools, :run_device, fn ^ios, "record-stop", [file: ^video] -> {:ok, ""} end)
    expect(Tools, :fetch_scratch_file, fn %{id: ^task_id}, ^video, [platform: :ios] -> :ok end)
    expect(Tools, :extract_recording_frames, fn ^video, ^folder -> :ok end)

    assert {:ok, %Demo{title: "Bills"}} =
             Pipeline.save_demo(task, %{"title" => "Bills", "summary" => "On the phone."}, ios)

    assert %Demo{title: "Bills"} = Pipeline.read_demo(task, :ios)
    assert Pipeline.read_demo(task) == nil
    refute File.exists?(Path.join(folder, "take.json"))
    assert_enqueued(worker: EncodeDemo, args: %{task_id: task_id, platform: :ios})
  end

  # The encode still runs, to say why there is no video.
  test "a device take that was lost, or never started, leaves no frames and still queues the encode", %{
    task: %{id: task_id} = task
  } do
    android = %OsProcess{platform: :android, task_id: task_id}
    folder = Path.join([task.scratch_path, "demo", "android"])
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "take.json"), ~s({"started_ms": 1}))
    expect(Tools, :run_device, fn ^android, "record-stop", _opts -> {:error, {:failed, "no device"}} end)
    reject(&Tools.extract_recording_frames/2)

    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Bills", "summary" => "On Android."}, android)
    refute File.exists?(Path.join(folder, "take.json"))
    assert_enqueued(worker: EncodeDemo, args: %{task_id: task_id, platform: :android})

    # With no take at all, nothing is asked of the device.
    reject(&Tools.run_device/3)
    assert {:ok, %Demo{}} = Pipeline.save_demo(task, %{"title" => "Bills", "summary" => "Again."}, android)
  end
end
