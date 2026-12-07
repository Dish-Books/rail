defmodule Rail.Pipeline.Utils.CuratorFilesTest do
  use Rail.DataCase, async: true

  alias Rail.Learnings
  alias Rail.Pipeline
  alias Rail.Roles

  setup %{project: project} do
    task = learnings_task(project, "CRF-1", :finalize)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    {:ok, task} = Pipeline.update_task(task, %{marked_ready_at: DateTime.utc_now()})
    {:ok, curator} = Roles.get_role(project_id: project.id, stage: :curator)

    %{task: task, curator: curator, dir: Path.join(task.scratch_path, "learnings")}
  end

  test "a curator's turn reads the task's files in its learnings folder, built afresh each turn", %{
    task: task,
    curator: curator,
    dir: dir
  } do
    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: curator.id, status: :running, started_at: DateTime.utc_now()})

    {:ok, _proposal} =
      Learnings.save_task_proposal(task, %{action: "add", rule: "Lock the row", kind: "convention", title: "Lock"})

    {:ok, [%{id: comment_id}, %{id: answer_id}]} =
      Learnings.record_corrections(task, [
        %Rail.Pipeline.Schemas.DiffComment{id: "dcm_crf", path: "a.ex", line_text: "Repo.update!(row)", body: "Lock it"},
        %Rail.Pipeline.Schemas.Question{id: "qst_crf", prompt: "Which lock?", status: :answered}
      ])

    files = Map.new(Pipeline.list_turn_files(task), &{&1.path, &1.data})

    assert files[Path.join(dir, "ticket.md")] == "# CRF-1 Work on CRF-1\n\nThe ticket.\n"
    assert files[Path.join(dir, "rules.md")] =~ "# The rules"
    assert files[Path.join(dir, "findings.md")] =~ "# Every finding on this task"
    assert files[Path.join(dir, "proposals.md")] =~ "Lock the row"

    assert files[Path.join(dir, "observations.md")] =~
             "## #{comment_id} · Diff comment\n\nLock it\n\n```\nRepo.update!(row)\n```"

    assert files[Path.join(dir, "observations.md")] =~ "## #{answer_id} · Answer\n\nWhich lock?\n"
    assert Map.has_key?(files, Path.join([dir, "transcripts", "curator-#{run.id}.md"]))
    refute Map.has_key?(files, Path.join(dir, "compare.diff"))
    refute File.exists?(dir)
  end

  test "a task its curator has not started on, or one no longer waiting marked ready, gets none", %{
    task: task,
    curator: curator,
    dir: dir
  } do
    learnings = &for(%{path: path} <- Pipeline.list_turn_files(&1), String.starts_with?(path, dir), do: path)
    assert [] = learnings.(task)

    {:ok, _run} =
      Pipeline.create_run(%{task_id: task.id, role_id: curator.id, status: :finished, started_at: DateTime.utc_now()})

    {:ok, unmarked} = Pipeline.update_task(task, %{marked_ready_at: nil})
    assert [] = learnings.(unmarked)
  end
end
