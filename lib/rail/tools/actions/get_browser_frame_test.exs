defmodule Rail.Tools.Actions.GetBrowserFrameTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Tools

  setup %{project: project} do
    scope = system_scope()

    {:ok, issue} = Issues.create_issue(scope, project, %{origin: :form, title: "Issue", description: "Browser Frame"})
    {:ok, task} = Pipeline.create_task(issue, :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    %{task: task}
  end

  test "a task with no browser has nothing to show", %{task: task} do
    assert Tools.get_browser_frame(task, "qa") == nil
  end
end
