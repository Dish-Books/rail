defmodule Rail.Pipeline.Actions.StartDemoTakeTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo
  alias Rail.Pipeline.Schemas.DemoBeat
  alias Rail.Pipeline.Workers.DeleteObjects

  setup %{project: project} do
    %{task: learnings_task(project, "SDT-1", :review)}
  end

  test "a browser take starts over: the last take's beats, cuts, write-up and video go", %{task: task} do
    video = "tasks/#{task.id}/demo/web/demo.webm"
    {:ok, _demo} = Pipeline.save_demo(task, %{"title" => "Bills", "summary" => "It works."})
    Repo.update_all(Demo, set: [video: video])
    {:ok, _beat} = Pipeline.save_demo_beat(task, :web, %{recorded_ms: 0, text: "Starting"})
    {:ok, _beat} = Pipeline.save_demo_beat(task, :ios, %{recorded_ms: 0, text: "On the phone"})
    {:ok, %Demo{cuts: [900]}} = Pipeline.save_demo_cut(task, :web, 900)

    assert {:ok, %Demo{cuts: [], title: nil, summary: nil, video: nil, take_started_at: nil}} =
             Pipeline.start_demo_take(task, :web)

    assert Pipeline.read_demo(task) == nil
    assert [] = Pipeline.list_demo_beats(task)
    assert [%DemoBeat{}] = Pipeline.list_demo_beats(task, :ios)
    assert_enqueued(worker: DeleteObjects, args: %{prefixes: [video]})
  end

  test "a device take keeps the last write-up and video until it is saved, and starts its clock", %{task: task} do
    started = DateTime.utc_now()
    {:ok, _demo} = Pipeline.save_demo_cut(task, :ios, 400)
    {:ok, %Demo{cuts: [400, 900]}} = Pipeline.save_demo_cut(task, :ios, 900)
    Repo.update_all(Demo, set: [title: "Bills", summary: "It works.", video: "tasks/#{task.id}/demo/ios/demo.webm"])

    assert {:ok, %Demo{cuts: [], title: "Bills", video: "tasks/" <> _key, take_started_at: ^started}} =
             Pipeline.start_demo_take(task, :ios, started)

    refute_enqueued(worker: DeleteObjects)
  end

  test "the first take of a task makes its demo's row", %{task: task} do
    assert {:ok, %Demo{platform: :android, cuts: []}} = Pipeline.start_demo_take(task, :android, DateTime.utc_now())
    assert {:ok, %Demo{platform: :web}} = Pipeline.start_demo_take(task, nil)
    refute_enqueued(worker: DeleteObjects)
  end
end
