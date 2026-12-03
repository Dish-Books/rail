defmodule Rail.Mcp.Utils.RunToolSaveReviewTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolSaveReview

  alias Rail.Pipeline

  setup %{project: project} do
    task = learnings_task(project, "RTR-1", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    %{task: %{task | checkout_path: Path.join(task.scratch_path, "worktree")}}
  end

  test "closing a round is receipted with its number, whatever arrived with it", %{task: task} do
    assert {:ok, "Round 1 saved. The round is finished; end the turn with what it found."} =
             run_tool_save_review(task, %{"findings" => []}, [])

    assert {:ok, "Round 2 saved." <> _rest} = run_tool_save_review(task, %{}, [])
    assert [%{round: 1}, %{round: 2}] = Pipeline.read_review(task)
  end

  test "past Review a save is refused with where the task is, for the agent to answer in the conversation", %{
    task: task
  } do
    assert {:refused, "Nothing saved: the review is finished and the task is at Finalize" <> rest} =
             run_tool_save_review(%{task | stage: :finalize}, %{}, [])

    assert rest =~ "in the conversation"

    assert {:refused, "Nothing saved: the review is finished and the task has merged" <> _rest} =
             run_tool_save_review(%{task | stage: :merged}, %{}, [])

    assert [] = Pipeline.read_review(task)
  end
end
