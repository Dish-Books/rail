defmodule Rail.Pipeline.Actions.ReadReviewTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline

  setup %{project: project} do
    task = learnings_task(project, "RDR-1", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    %{task: task}
  end

  test "each finished pass reads in round order with its time, the commit it read and when the review finished", %{
    task: task
  } do
    put_review(task, [
      %{round: 2, saved_at: ~U[2026-10-05 12:00:00Z], finished_at: ~U[2026-10-05 13:00:00Z]},
      %{round: 1, saved_at: ~U[2026-10-04 12:00:00Z], head: "abc"}
    ])

    assert [
             %{round: 1, saved_at: ~U[2026-10-04 12:00:00.000000Z], head: "abc", finished_at: nil},
             %{
               round: 2,
               saved_at: ~U[2026-10-05 12:00:00.000000Z],
               head: nil,
               finished_at: ~U[2026-10-05 13:00:00.000000Z]
             }
           ] = Pipeline.read_review(task)
  end

  test "a task with no pass saved reads as none", %{task: task} do
    assert Pipeline.read_review(task) == []
  end
end
