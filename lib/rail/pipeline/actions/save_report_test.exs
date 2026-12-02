defmodule Rail.Pipeline.Actions.SaveReportTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline

  setup %{project: project} do
    task = learnings_task(project, "SRP-1", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    %{task: task}
  end

  test "a report saves trimmed in place of the role's last, and is broadcast", %{task: %{id: task_id} = task} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")

    assert {:ok, "Saving twice shows two rows."} = Pipeline.save_report(task, :qa, "  Saving twice shows two rows.\n")
    assert_received {:output_saved, ^task_id}

    assert {:ok, "One row now."} = Pipeline.save_report(task, :qa, "One row now.")
    assert [qa: "One row now."] = Pipeline.read_reports(task)
  end

  test "QA for iOS and Android saves as its platform's report", %{task: task} do
    {:ok, _saved} = Pipeline.save_report(task, :qa, "Web is fine.")
    {:ok, _saved} = Pipeline.save_report(task, :qa, "The iPhone is fine.", :ios)
    {:ok, _saved} = Pipeline.save_report(task, :qa, "The Pixel is fine.", :android)

    assert [qa: "Web is fine.", qa_ios: "The iPhone is fine.", qa_android: "The Pixel is fine."] =
             Pipeline.read_reports(task)
  end

  test "an empty report is refused and nothing is saved", %{task: task} do
    assert {:error, :empty_report} = Pipeline.save_report(task, :review, " \n ")
    assert [] = Pipeline.read_reports(task)
  end
end
