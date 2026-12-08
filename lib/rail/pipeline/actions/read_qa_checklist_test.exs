defmodule Rail.Pipeline.Actions.ReadQaChecklistTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.QaChecklist

  setup %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Read Checklist"})

    {:ok, task} = Pipeline.create_task(issue, :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    %{task: task}
  end

  test "reads back what the pass saved, outcomes and all", %{task: task} do
    put_qa_checklist(task, [
      %{key: "bill-saves", title: "A bill saves", criterion: "A bill saves", outcome: "pass", note: "it did"},
      %{key: "totals", title: "The totals agree", outcome: "pending"}
    ])

    assert {:ok, %QaChecklist{checks: [saved, totals]}} = Pipeline.read_qa_checklist(task)
    assert %{key: "bill-saves", outcome: :pass, note: "it did", criterion: "A bill saves"} = saved
    assert %{key: "totals", outcome: :pending, note: nil} = totals
  end

  test "web's is read for no platform, and another platform's only for it", %{task: task} do
    put_qa_checklist(task, [%{key: "camera", title: "The camera opens"}], :ios)

    assert {:error, :qa_checklist_not_found} = Pipeline.read_qa_checklist(task)
    assert {:ok, %QaChecklist{platform: :ios, checks: [%{key: "camera"}]}} = Pipeline.read_qa_checklist(task, :ios)
  end

  test "a pass that has not written one yet says which nothing that is", %{task: task} do
    assert {:error, :qa_checklist_not_found} = Pipeline.read_qa_checklist(task)
  end
end
