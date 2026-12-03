defmodule Rail.Pipeline.Actions.ReadDemoTest do
  use Rail.DataCase, async: true

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Demo

  setup %{project: project} do
    %{task: learnings_task(project, "RDM-1", :review)}
  end

  test "reads what the run said it filmed", %{task: task} do
    {:ok, _demo} =
      Pipeline.save_demo(task, %{
        "title" => "Bills can be entered from a photo",
        "summary" => "A photographed bill is read, checked and saved.",
        "not_shown" => "The Stripe callback, which needs a real card."
      })

    assert %Demo{
             title: "Bills can be entered from a photo",
             summary: "A photographed bill is read, checked and saved.",
             not_shown: "The Stripe callback, which needs a real card."
           } = Pipeline.read_demo(task)
  end

  test "a walkthrough that covered everything says nothing about what it did not", %{task: task} do
    {:ok, _demo} = Pipeline.save_demo(task, %{"title" => "Bills", "summary" => "It works.", "not_shown" => "   "})

    assert %Demo{not_shown: nil} = Pipeline.read_demo(task)
  end

  test "a task whose run has not saved a write-up has no demo, though its take has a row", %{task: task} do
    assert Pipeline.read_demo(task) == nil
    assert Pipeline.get_demo(task) == nil

    {:ok, _demo} = Pipeline.start_demo_take(task, :web)

    assert Pipeline.read_demo(task) == nil
    assert %Demo{platform: :web, summary: nil} = Pipeline.get_demo(task)
  end
end
