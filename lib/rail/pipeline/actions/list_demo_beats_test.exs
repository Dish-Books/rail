defmodule Rail.Pipeline.Actions.ListDemoBeatsTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DemoBeat

  setup %{project: project} do
    task = learnings_task(project, "LDB-1", :review)
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task.id}")

    %{task: task}
  end

  test "lists every beat in the order it plays, and each caption saved tells the open page", %{
    task: %{id: task_id} = task
  } do
    {:ok, _beat} =
      Pipeline.save_demo_beat(task, :web, %{
        recorded_ms: 4200,
        text: "Entering a bill",
        criterion: "A bill can be entered"
      })

    {:ok, _beat} = Pipeline.save_demo_beat(task, nil, %{recorded_ms: 0, text: " Starting on the bills page "})

    assert [
             %DemoBeat{at_ms: 0, recorded_ms: 0, text: "Starting on the bills page", criterion: nil},
             %DemoBeat{at_ms: 4200, recorded_ms: 4200, text: "Entering a bill", criterion: "A bill can be entered"}
           ] = Pipeline.list_demo_beats(task)

    assert_received {:output_saved, ^task_id}
  end

  test "a beat plays where the video put it, and remembers where it was said", %{task: task} do
    Repo.insert!(%DemoBeat{task_id: task.id, recorded_ms: 95_000, video_ms: 31_000, text: "Saved exactly as entered"})

    assert [%DemoBeat{at_ms: 31_000, recorded_ms: 95_000}] = Pipeline.list_demo_beats(task)
  end

  test "each platform has its own beats, and a run that has narrated nothing yet has none", %{task: task} do
    {:ok, _beat} = Pipeline.save_demo_beat(task, :ios, %{recorded_ms: 0, text: "On the phone"})

    assert Pipeline.list_demo_beats(task) == []
    assert [%DemoBeat{platform: :ios, text: "On the phone"}] = Pipeline.list_demo_beats(task, :ios)
  end

  test "a caption with no words is refused, and one with no criterion is getting from one place to another", %{
    task: task
  } do
    assert {:error, changeset} = Pipeline.save_demo_beat(task, :web, %{recorded_ms: 0, text: "  "})
    assert %{text: ["can't be blank"]} = errors_on(changeset)

    {:ok, _beat} = Pipeline.save_demo_beat(task, :web, %{recorded_ms: 0, text: "Signing in", criterion: "  "})
    assert [%DemoBeat{criterion: nil}] = Pipeline.list_demo_beats(task)
  end
end
