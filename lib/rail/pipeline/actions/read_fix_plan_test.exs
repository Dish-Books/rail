defmodule Rail.Pipeline.Actions.ReadFixPlanTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.FixPlan

  setup %{project: project} do
    task = learnings_task(project, "RFP-1", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    %{task: task}
  end

  test "reads back what was saved", %{task: task} do
    put_fix_plan(task, %{
      round: 2,
      plan: "### What changes",
      covered_keys: ["nil-crash"],
      covered_comments: 1,
      version: 3,
      saved_at: "2026-10-12T16:42:00.000000Z",
      approved_by: "Michael Kim",
      approved_at: "2026-10-12T16:58:00.000000Z",
      findings: [%{key: "nil-crash", title: "Nil crashes"}],
      comments: [%{number: 1, kind: "diff", place: "a.ex:3", text: "Keep it."}]
    })

    assert %FixPlan{
             round: 2,
             version: 3,
             covered_keys: ["nil-crash"],
             covered_comments: 1,
             approved_by: "Michael Kim",
             approved_at: ~U[2026-10-12 16:58:00.000000Z],
             findings: [%FixPlan.Finding{key: "nil-crash", title: "Nil crashes"}],
             comments: [%FixPlan.Comment{number: 1, kind: :diff, place: "a.ex:3", text: "Keep it."}]
           } = Pipeline.read_fix_plan(task)
  end

  test "a task with none reads as no plan", %{task: task} do
    assert Pipeline.read_fix_plan(task) == nil
  end
end
