defmodule Rail.Pipeline.Actions.RetryRunTest do
  use Rail.DataCase, async: true

  import Rail.Pipeline.Utils.WithTaskLock

  alias Rail.Git
  alias Rail.Issues.Schemas.IssueStage
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    task = learnings_task(project, "RTR-1", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: worktree})
    stub(Git, :get_or_create_checkout, fn _project, _task -> {:ok, worktree} end)

    stub(Git, :branch_fingerprint, fn %{checkout_path: ^worktree} ->
      %{head_sha: String.duplicate("a", 40), dirty_digest: String.duplicate("0", 64)}
    end)

    stub(Git, :load_diff, fn _scope, %{checkout_path: ^worktree}, :branch -> {:ok, []} end)

    run = fn stage, attrs ->
      {:ok, role} = Roles.get_role(project_id: project.id, stage: stage)

      {:ok, run} =
        Pipeline.create_run(
          Map.merge(%{task_id: task.id, role_id: role.id, status: :finished, started_at: DateTime.utc_now()}, attrs)
        )

      run
    end

    %{task: task, run: run}
  end

  test "a failed check starts again on a clean conversation", %{run: run} do
    %Run{id: qa_id} = qa = run.(:qa, %{error: "Chrome went away", conversation_id: "sess_qa"})

    expect(Tools, :start_os_process, fn %Run{id: ^qa_id, conversation_id: nil} = spawned, argv ->
      refute "--resume" in argv
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{id: ^qa_id}} = Pipeline.retry_run(system_scope(), qa)
  end

  test "QA skipped on its round starts on a clean conversation", %{run: run} do
    %Run{id: qa_id} = qa = run.(:qa, %{stage_outcome: :skipped, conversation_id: "sess_qa"})

    expect(Tools, :start_os_process, fn %Run{id: ^qa_id, conversation_id: nil} = spawned, _argv ->
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{id: ^qa_id, stage_outcome: :in_progress}} = Pipeline.retry_run(system_scope(), qa)
  end

  test "a failed check on one platform starts again on that platform, and the others are left alone", %{
    task: task,
    run: run
  } do
    {:ok, _task} = Pipeline.update_task(task, %{added_platforms: [:android]})
    %Run{id: web_id} = run.(:qa, %{stage_outcome: :done})
    %Run{id: android_id} = android = run.(:qa, %{platform: :android, error: "You've hit your 5-hour limit"})

    expect(Tools, :start_os_process, fn %Run{id: ^android_id, platform: :android} = spawned, _argv ->
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{id: ^android_id}} = Pipeline.retry_run(system_scope(), android)
    assert %Run{status: :finished, stage_outcome: :done} = Repo.get!(Run, web_id)
  end

  test "starts a run given only its id", %{run: run} do
    %Run{id: qa_id} = run.(:qa, %{error: "Chrome went away"})

    expect(Tools, :start_os_process, fn %Run{id: ^qa_id} = spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

    assert {:ok, %Run{id: ^qa_id}} = Pipeline.retry_run(system_scope(), %Run{id: qa_id})
  end

  test "the review agent picks its conversation up again", %{run: run} do
    %Run{id: lead_id} =
      lead = run.(:review_lead, %{error: "The review agent did not save its review.", conversation_id: "sess_lead"})

    expect(Tools, :start_os_process, fn %Run{id: ^lead_id, conversation_id: "sess_lead"} = spawned, _argv ->
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{id: ^lead_id}} = Pipeline.retry_run(system_scope(), lead)
  end

  test "a failed custom stage starts again at its stage, with the issue's copy of its prompt", %{
    project: project,
    task: task
  } do
    stages = [%IssueStage{stage: :custom, name: "License check", prompt: "Check each license."}]
    task.issue |> Ecto.Changeset.change() |> Ecto.Changeset.put_embed(:stages, stages) |> Repo.update!()
    {:ok, task} = Pipeline.update_task(task, %{stage: :custom, custom_stage: "License check"})
    {:ok, role} = Roles.get_custom_stage_role(project.id, "License check")

    {:ok, %Run{id: run_id} = failed} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        error: "It broke.",
        started_at: DateTime.utc_now()
      })

    expect(Tools, :start_os_process, fn %Run{id: ^run_id} = spawned, argv ->
      assert "Check each license." in argv
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{id: ^run_id}} = Pipeline.retry_run(system_scope(), failed)
  end

  test "a failed curator at Finalize starts again in its own conversation, and the review agent is left alone", %{
    task: task,
    run: run
  } do
    {:ok, _finalize} = Pipeline.update_task(task, %{stage: :finalize, marked_ready_at: DateTime.utc_now()})
    %Run{id: lead_id} = run.(:review_lead, %{stage_outcome: :done, conversation_id: "sess_lead"})
    %Run{id: curator_id} = curator = run.(:curator, %{error: "Exited with code 1", conversation_id: "sess_curator"})

    test = self()

    expect(Tools, :start_os_process, 3, fn %Run{id: ^curator_id, conversation_id: "sess_curator"} = spawned,
                                           ["-p", prompt | _rest] ->
      send(test, {:spawned, prompt})
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %Run{id: ^curator_id, status: :running} = retried} = Pipeline.retry_run(system_scope(), curator)
    assert_received {:spawned, retry_prompt}

    retried = Repo.preload(retried, [:task, :role], force: true)
    {:ok, _first} = Pipeline.start_curator_run(retried)
    assert_received {:spawned, ^retry_prompt}
    {:ok, _again} = Pipeline.start_curator_run(retried, new_pass: true)
    assert_received {:spawned, again_prompt}
    assert again_prompt != retry_prompt
    assert %Run{status: :finished, stage_outcome: :done} = Repo.get!(Run, lead_id)
  end

  test "a run deleted while the retry waited on the task's lock is not retried", %{task: task, run: run} do
    %Run{id: lead_id} = lead = run.(:review_lead, %{error: "It broke.", conversation_id: "sess_lead"})
    reject(Tools, :start_os_process, 2)

    pending =
      with_task_lock(task.id, fn ->
        pending = Elixir.Task.async(fn -> Pipeline.retry_run(system_scope(), lead) end)
        refute Elixir.Task.yield(pending, 100)
        Repo.delete_all(from(r in Run, where: r.id == ^lead_id))
        pending
      end)

    assert {:error, :not_retryable} = Elixir.Task.await(pending)
  end

  test "a run that no longer exists is not retried", %{run: run} do
    %Run{id: lead_id} = lead = run.(:review_lead, %{error: "It broke."})
    Repo.delete_all(from(r in Run, where: r.id == ^lead_id))

    assert {:error, :not_retryable} = Pipeline.retry_run(system_scope(), lead)
    assert {:error, :not_retryable} = Pipeline.retry_run(system_scope(), %Run{id: lead_id})
  end

  test "is refused for a run that has not failed, one of another step, while anything works, or outside the project",
       %{task: task, run: run} do
    reject(Tools, :start_os_process, 2)

    assert {:error, :not_retryable} = Pipeline.retry_run(system_scope(), run.(:review, %{}))
    assert {:error, :not_retryable} = Pipeline.retry_run(system_scope(), run.(:engineer, %{error: "It broke."}))
    assert {:error, :not_found} = Pipeline.retry_run(user_scope(), run.(:qa, %{error: "It broke."}))

    {:ok, _engineer} = Pipeline.update_task(task, %{stage: :engineer})
    _working = run.(:plan, %{status: :running})
    assert {:error, :stage_running} = Pipeline.retry_run(system_scope(), run.(:demo, %{error: "It broke."}))
  end
end
