defmodule Rail.Pipeline.Actions.CarryScreenTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Screen

  setup %{project: project} do
    task = learnings_task(project, "CSC-1", :review)
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task.id}")
    Repo.insert!(%Round{task_id: task.id, number: 1})

    for key <- ["toolbar", "file-list"] do
      Repo.insert!(%Screen{
        task_id: task.id,
        key: key,
        label: key,
        file: "screens/#{key}/1.jpg",
        commit: "c1",
        browser: "explorer-1",
        taken_at: ~U[2026-10-08 09:00:00.000000Z],
        round: 1
      })
    end

    Repo.insert!(%Round{task_id: task.id, number: 2})

    %{task: task}
  end

  test "carries a state into the current round as it is, so Screens shows it beside this round's", %{
    task: %{id: task_id} = task
  } do
    assert {:ok, %Screen{key: "toolbar", round: 2, commit: "c1", taken_at: ~U[2026-10-08 09:00:00.000000Z]}} =
             Pipeline.carry_screen(task, "toolbar")

    assert [%Screen{key: "toolbar", round: 2, file: "screens/toolbar/1.jpg", commit: "c1", browser: "explorer-1"}] =
             Pipeline.list_screens(task)

    assert_received {:output_saved, ^task_id}
  end

  test "refuses a state this round already has, and one no round shot", %{task: task} do
    {:ok, _carried} = Pipeline.carry_screen(task, "toolbar")

    assert {:error, :current} = Pipeline.carry_screen(task, "toolbar")
    assert {:error, :not_found} = Pipeline.carry_screen(task, "activity")
  end

  test "a task with no round yet has nothing earlier to carry", %{project: project} do
    task = learnings_task(project, "CSC-2", :review)

    Repo.insert!(%Screen{
      task_id: task.id,
      key: "toolbar",
      label: "Toolbar",
      file: "screens/toolbar/1.jpg",
      taken_at: DateTime.utc_now()
    })

    assert {:error, :current} = Pipeline.carry_screen(task, "toolbar")
  end

  test "carries an iOS state forward on iOS's screens", %{task: task} do
    Repo.insert!(%Screen{
      task_id: task.id,
      platform: :ios,
      key: "ios-toolbar",
      label: "Toolbar",
      file: "ios/screens/ios-toolbar/1.jpg",
      commit: "c1",
      taken_at: DateTime.utc_now(),
      round: 1
    })

    assert {:error, :not_found} = Pipeline.carry_screen(task, "ios-toolbar")
    assert {:ok, %Screen{key: "ios-toolbar", round: 2}} = Pipeline.carry_screen(task, "ios-toolbar", :ios)

    assert [%Screen{key: "ios-toolbar", round: 2, file: "ios/screens/ios-toolbar/1.jpg"}] =
             Pipeline.list_screens(task, platform: :ios)
  end
end
