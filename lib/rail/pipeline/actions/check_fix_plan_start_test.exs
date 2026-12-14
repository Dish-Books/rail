defmodule Rail.Pipeline.Actions.CheckFixPlanStartTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Finding
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Roles
  alias Rail.Users

  setup %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Check Fix Plan Start"})

    {:ok, task} = Pipeline.create_task(issue, :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :review_lead)

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :finished, started_at: DateTime.utc_now()})

    {:ok, ada} =
      Users.register_oauth_user(%{github_id: "gh_cfps_ada", login: "ada-check-fix-plan", email: "ada-cfps@example.com"})

    %{task: task, run: run, ada: ada, scope: user_scope(user: %{ada | project_ids: [project.id]})}
  end

  test "goes once every question is answered, every finding ruled and filed and nothing of the reader's unsent", %{
    task: task,
    run: run,
    ada: ada,
    scope: scope
  } do
    ruled = %Finding{key: "ruled", decision: :fix, recommendation: :fix}
    unruled = %Finding{key: "unruled", recommendation: :skip}
    unfiled = %Finding{key: "unfiled", decision: :new_issue, recommendation: :fix}

    question = Repo.insert!(%Question{task_id: task.id, run_id: run.id, prompt: "Which cache?"})
    assert {:error, {:unanswered_questions, 1}} = Pipeline.check_fix_plan_start(scope, task, [unruled])
    Repo.update!(Question.changeset(question, %{status: :dismissed}))

    assert {:error, {:undecided_findings, 1}} = Pipeline.check_fix_plan_start(scope, task, [ruled, unruled, unfiled])
    assert {:error, {:unfiled_issues, 1}} = Pipeline.check_fix_plan_start(scope, task, [ruled, unfiled])

    Repo.insert!(%PlanComment{
      task_id: task.id,
      user_id: ada.id,
      target: :fix_plan,
      element_kind: :file,
      element_label: "File 1",
      element_occurrence: 1,
      element_text: "lib/a.ex",
      body: "Not this file."
    })

    assert {:error, {:unsent_comments, 1}} = Pipeline.check_fix_plan_start(scope, task, [ruled])
    assert :ok = Pipeline.check_fix_plan_start(system_scope(), task, [ruled])
  end
end
