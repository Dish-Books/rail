defmodule Rail.Pipeline.Utils.TaskDocumentFilesTest do
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.IssueStage
  alias Rail.Pipeline

  setup %{project: project} do
    task = learnings_task(project, "TDF-1", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    stages = [%IssueStage{stage: :custom, name: "License check", prompt: "Check."}, %IssueStage{stage: :review}]
    issue = task.issue |> Ecto.Changeset.change() |> Ecto.Changeset.put_embed(:stages, stages) |> Repo.update!()

    %{task: %{task | issue: issue}, at: &Path.join(task.scratch_path, &1)}
  end

  test "a turn reads each saved document at the path its agent's prompt names", %{task: task, at: at} do
    put_report(task, :engineer, "Guarded the nil.")
    put_report(task, :qa_ios, "The iPhone is fine.")
    put_review(task, [%{round: 1, saved_at: "2026-10-14T10:00:00Z", head: "abc"}])

    put_fix_plan(task, %{
      round: 1,
      plan: "Guard nil.",
      findings: [%{key: "nil-crash", title: "Nil crashes"}],
      comments: [%{number: 1, kind: "diff", place: "a.ex:3", text: "Keep it."}]
    })

    put_stage_output(task, 1, "License check", "All MIT.")
    put_qa_checklist(task, [%{key: "filters", title: "Filters narrow the list"}])
    put_qa_checklist(task, [%{key: "camera", title: "The camera opens"}], :android)

    files = Map.new(Pipeline.list_turn_files(task), &{&1.path, &1})

    assert %{data: "Guarded the nil.\n", mode: 0o644} = files[at.("reports/engineer.md")]
    assert %{data: "The iPhone is fine.\n"} = files[at.("reports/qa-ios.md")]
    assert %{data: "All MIT.\n"} = files[at.("stages/1-license-check.md")]

    assert %{"passes" => [%{"round" => 1, "head" => "abc", "saved_at" => "2026-10-14T10:00:00.000000Z"}]} =
             Jason.decode!(files[at.("reviews/TDF-1.json")].data)

    assert %{
             "round" => 1,
             "plan" => "Guard nil.",
             "findings" => [%{"key" => "nil-crash", "title" => "Nil crashes"}],
             "comments" => [%{"number" => 1, "kind" => "diff", "place" => "a.ex:3", "text" => "Keep it."}]
           } = Jason.decode!(files[at.("fix_plans/TDF-1.json")].data)

    assert %{"checks" => [%{"key" => "filters", "outcome" => "pending", "carried" => false}]} =
             Jason.decode!(files[at.("qa/checklist.json")].data)

    assert %{"checks" => [%{"key" => "camera"}]} = Jason.decode!(files[at.("qa/android/checklist.json")].data)
    refute File.exists?(at.("reports"))
  end

  test "a task with nothing saved gives its turn none of them", %{task: task} do
    documents = ~r/\A(reports|reviews|fix_plans|stages|qa)\//

    assert [] =
             for(
               %{path: path} <- Pipeline.list_turn_files(task),
               Path.relative_to(path, task.scratch_path) =~ documents,
               do: path
             )
  end
end
