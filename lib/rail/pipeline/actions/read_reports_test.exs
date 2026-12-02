defmodule Rail.Pipeline.Actions.ReadReportsTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline

  test "reads the round's reports in the order the roles work, leaving out a role with none", %{project: project} do
    task = learnings_task(project, "RRP-1", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    assert [] = Pipeline.read_reports(task)

    {:ok, _saved} = Pipeline.save_report(task, :review, "Nothing to report.")
    {:ok, _saved} = Pipeline.save_report(task, :engineer, "Guarded the nil.")

    assert [engineer: "Guarded the nil.", review: "Nothing to report."] = Pipeline.read_reports(task)
  end
end
