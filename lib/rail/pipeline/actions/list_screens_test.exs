defmodule Rail.Pipeline.Actions.ListScreensTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.FindingEvidence
  alias Rail.Pipeline.Schemas.Screen

  setup %{project: project} do
    %{task: learnings_task(project, "LSC-1", :review)}
  end

  test "lists each state by its shot, by label then key, with what cites that picture", %{task: task} do
    for {key, stamp, label} <- [
          {"toolbar", "3", "Toolbar"},
          {"file-list", "2", "File list just after Send"},
          {"activity", "4", "Toolbar"}
        ] do
      Repo.insert!(%Screen{
        task_id: task.id,
        key: key,
        label: label,
        file: "screens/#{key}/#{stamp}.jpg",
        commit: "c#{stamp}",
        browser: "explorer-1",
        taken_at: ~U[2026-10-08 09:00:00.000000Z]
      })
    end

    for {key, path} <- [{"count-stale", "evidence/count-stale/12-2.jpg"}, {"toolbar-old", "screens/toolbar/1.jpg"}] do
      Repo.insert!(%Finding{
        task_id: task.id,
        key: key,
        kind: :screen,
        raised_by: :explorer,
        round: 1,
        title: "The file list still counts unsent comments",
        severity: :major,
        recommendation: :fix,
        evidence: [%FindingEvidence{name: "The list", kind: :screenshot, path: path}, %FindingEvidence{text: "Said"}]
      })
    end

    assert [
             %Screen{
               key: "file-list",
               label: "File list just after Send",
               file: "screens/file-list/2.jpg",
               commit: "c2",
               browser: "explorer-1",
               findings: [%{key: "count-stale", title: "The file list still counts unsent comments"}]
             },
             %Screen{key: "activity", label: "Toolbar", file: "screens/activity/4.jpg", findings: []},
             %Screen{key: "toolbar", commit: "c3", taken_at: ~U[2026-10-08 09:00:00.000000Z], findings: []}
           ] = Pipeline.list_screens(task)
  end

  test "lists only the newest round's states, or every round's when asked", %{task: task} do
    for {key, round} <- [{"toolbar", 2}, {"file-list", 3}, {"activity", 0}] do
      Repo.insert!(%Screen{
        task_id: task.id,
        key: key,
        label: key,
        file: "screens/#{key}/1.jpg",
        taken_at: DateTime.utc_now(),
        round: round
      })
    end

    assert [%Screen{key: "file-list", round: 3}] = Pipeline.list_screens(task)

    assert [%Screen{key: "activity", round: 0}, %Screen{key: "file-list", round: 3}, %Screen{key: "toolbar", round: 2}] =
             Pipeline.list_screens(task, all_rounds: true)
  end

  test "keeps each platform's states apart", %{task: task} do
    for platform <- [:web, :ios] do
      Repo.insert!(%Screen{
        task_id: task.id,
        platform: platform,
        key: "#{platform}-toolbar",
        label: "Toolbar",
        file: "screens/#{platform}-toolbar/1.jpg",
        taken_at: DateTime.utc_now()
      })
    end

    assert [%Screen{key: "web-toolbar"}] = Pipeline.list_screens(task)
    assert [%Screen{key: "web-toolbar"}] = Pipeline.list_screens(task, platform: :web)
    assert [%Screen{key: "ios-toolbar"}] = Pipeline.list_screens(task, platform: :ios)
    assert [] = Pipeline.list_screens(task, platform: :android)
  end

  test "a task with no screens has none", %{task: task} do
    assert [] = Pipeline.list_screens(task)
  end
end
