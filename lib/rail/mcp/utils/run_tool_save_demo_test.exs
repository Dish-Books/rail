defmodule Rail.Mcp.Utils.RunToolSaveDemoTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolSaveDemo

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo

  setup %{project: project} do
    %{task: learnings_task(project, "RTD-1", :review)}
  end

  test "a good save is receipted by its title", %{task: task} do
    assert {:ok, "Write-up saved: One round."} =
             run_tool_save_demo(task, %{"title" => "One round", "summary" => "Shown.", "video" => "x"}, [])

    assert %Demo{title: "One round"} = Pipeline.read_demo(task)
  end

  test "a refusal is passed back as the changeset", %{task: task} do
    assert {:error, %Ecto.Changeset{valid?: false}} = run_tool_save_demo(task, %{"title" => "One round"}, [])
  end
end
