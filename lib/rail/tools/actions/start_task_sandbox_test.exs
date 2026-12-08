defmodule Rail.Tools.Actions.StartTaskSandboxTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  test "starts the task's pod as a command would, with nothing to run in it", %{project: %{id: project_id} = project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Pod", description: "Its disk"})
    {:ok, %Task{id: task_id} = task} = Pipeline.create_task(issue, :engineer)
    sandbox = running_sandbox(task_id)

    expect(Rail.Tools.Utils.StartSandbox, :start_sandbox, fn %OsProcess{
                                                               task_id: ^task_id,
                                                               reserved_cpus: nil,
                                                               task: %Task{project: %Project{id: ^project_id}}
                                                             } ->
      {:ok, sandbox}
    end)

    assert {:ok, ^sandbox} = Tools.start_task_sandbox(task)
  end
end
