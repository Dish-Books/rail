defmodule Rail.Pipeline.Schemas.TaskTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Schemas.IssueStage
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Question
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Roles.Schemas.Role

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :plan)

    {:ok, %Issue{id: issue_id} = issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Task Schema Issue"})

    {:ok, %Task{id: task_id} = task} = Pipeline.create_task(issue, :plan)

    %{project: project, issue: issue, issue_id: issue_id, task: task, task_id: task_id, role: role}
  end

  test "an issue has at most one task", %{project: project, issue: issue, issue_id: issue_id} do
    attrs = %{issue_id: issue_id, branch_name: "wt", checkout_path: "/tmp/wt", scratch_path: "/tmp/scratch"}

    assert {:error, changeset} = %Task{} |> Task.changeset(attrs, project.id) |> Repo.insert()
    assert %{issue_id: ["has already been taken"]} = errors_on(changeset)

    assert {:error, :task_exists} = Pipeline.create_task(issue, :plan)
  end

  test "changeset validates required fields" do
    assert %{project_id: ["can't be blank"], issue_id: ["can't be blank"]} = errors_on(Task.changeset(%Task{}, %{}))
    assert %{stage: ["can't be blank"]} = errors_on(Task.changeset(%Task{}, %{stage: nil}))
  end

  test "changeset accepts valid attributes and sets defaults", %{project: project, issue_id: issue_id} do
    attrs = %{
      issue_id: issue_id,
      branch_name: "core-feature",
      checkout_path: "/tmp/repos/task-schema/.worktrees/core-feature",
      scratch_path: Path.join(System.tmp_dir!(), "rail_test_scratch_#{System.unique_integer([:positive])}")
    }

    changeset = Task.changeset(%Task{}, attrs, project.id)

    assert changeset.valid?
    assert get_field(changeset, :stage) == :plan
    assert get_field(changeset, :branch_name) == "core-feature"
  end

  test "changeset validates enum types", %{project: project} do
    assert %{stage: ["is invalid"]} = errors_on(Task.changeset(%Task{}, %{stage: "invalid_stage"}, project.id))
  end

  test "ignores project_id passed in attrs to prevent unverified overrides", %{project: project} do
    attrs = %{
      project_id: "prj_untrusted",
      branch_name: "wt",
      checkout_path: "/tmp/wt",
      scratch_path: "/tmp/scratch"
    }

    changeset = Task.changeset(%Task{}, attrs, project.id)

    assert get_field(changeset, :project_id) == project.id
  end

  test "validates foreign key on project_id", %{project: project} do
    issue =
      %Issue{origin: :form}
      |> Issue.changeset(%{
        project_id: project.id,
        identifier: "TSK-2",
        title: "Untasked Issue",
        state: :todo
      })
      |> Repo.insert!()

    attrs = %{issue_id: issue.id, branch_name: "wt", checkout_path: "/tmp/wt", scratch_path: "/tmp/scratch"}

    assert {:error, changeset} = %Task{} |> Task.changeset(attrs, "prj_missing") |> Repo.insert()
    assert %{project_id: ["does not exist"]} = errors_on(changeset)
  end

  test "preloads its project, issue, questions and runs", %{
    task: task,
    task_id: task_id,
    issue_id: issue_id,
    project: %{id: project_id},
    role: role
  } do
    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        started_at: DateTime.utc_now()
      })

    Repo.insert!(%Question{task_id: run.task_id, run_id: run.id, prompt: "Question prompt 12609?"})

    assert %Task{
             project: %{id: ^project_id},
             issue: %{id: ^issue_id},
             questions: [%Question{task_id: ^task_id}],
             runs: [%Run{task_id: ^task_id}]
           } = Repo.preload(task, [:project, :issue, :questions, :runs])
  end

  test "running?/1 is true when any run on the task is executing", %{task: task, role: role} do
    refute Task.running?(%{task | runs: []})
    refute Task.running?(task)

    {:ok, idle} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :finished, started_at: DateTime.utc_now()})

    refute Task.running?(%{task | runs: [idle]})

    {:ok, busy} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    assert Task.running?(%{task | runs: [idle, busy]})
  end

  test "running?/1 leaves out a curator mid-turn when its role is loaded, and counts it when not", %{task: task} do
    {:ok, curator} = Roles.get_role(project_id: task.project_id, stage: :curator)

    {:ok, reading} =
      Pipeline.create_run(%{task_id: task.id, role_id: curator.id, status: :running, started_at: DateTime.utc_now()})

    refute Task.running?(%{task | runs: [%{reading | role: curator}]})
    assert Task.running?(%{task | runs: [reading]})
  end

  test "running_run/1 skips the curator and names the earliest started of the runs in flight", %{task: task} do
    {:ok, curator} = Roles.get_role(project_id: task.project_id, stage: :curator)
    {:ok, demo} = Roles.get_role(project_id: task.project_id, stage: :demo)
    {:ok, qa} = Roles.get_role(project_id: task.project_id, stage: :qa)
    start = fn role, status, at -> %{task_id: task.id, role_id: role.id, status: status, started_at: at} end

    {:ok, reading} = Pipeline.create_run(start.(curator, :running, ~U[2026-01-01 09:00:00Z]))
    {:ok, %Run{id: recording_id}} = Pipeline.create_run(start.(demo, :running, ~U[2026-01-01 10:00:00Z]))
    {:ok, _queued} = Pipeline.create_run(start.(qa, :waiting_for_resources, ~U[2026-01-01 11:00:00Z]))
    {:ok, _finished} = Pipeline.create_run(start.(qa, :finished, ~U[2026-01-01 08:00:00Z]))

    assert %Run{id: ^recording_id, role: %Role{stage: :demo}} = task |> Repo.preload(runs: :role) |> Task.running_run()

    {:ok, %Run{id: tied_id}} = Pipeline.create_run(start.(qa, :running, ~U[2026-01-01 10:00:00Z]))
    first_id = Enum.min([recording_id, tied_id])

    assert %Run{id: ^first_id} = task |> Repo.preload(runs: :role) |> Task.running_run()

    assert nil == Task.running_run(%{task | runs: [%{reading | role: curator}]})
    assert nil == Task.running_run(task)
  end

  test "plan_sent?/1 is true only at Plan with the first round sent and not approved, and false without rounds" do
    now = DateTime.utc_now()
    sent = %Round{number: 1, ready_at: now}

    assert Task.plan_sent?(%Task{stage: :plan, rounds: [sent, %Round{number: 2}]})
    refute Task.plan_sent?(%Task{stage: :plan, rounds: [%{sent | ready_at: nil}]})
    refute Task.plan_sent?(%Task{stage: :plan, rounds: [%{sent | approved_at: now}]})
    refute Task.plan_sent?(%Task{stage: :engineer, rounds: [sent]})
    refute Task.plan_sent?(%Task{stage: :plan, rounds: []})
    refute Task.plan_sent?(%Task{stage: :plan})
  end

  test "checkout_present?/1 answers from the row, from the task's start until its cleanup, whatever is on disk", %{
    task: task
  } do
    task = %{task | checkout_path: Path.join(System.tmp_dir!(), "rail_wtp_#{System.unique_integer([:positive])}")}
    assert Task.checkout_present?(task)
    assert Task.repo_path(task) == task.checkout_path <> ".git"
    refute File.exists?(Task.repo_path(task))

    refute Task.checkout_present?(%{task | checkout_path: nil})
    refute Task.checkout_present?(%{task | cleaned_up_at: DateTime.utc_now()})
  end

  test "return_to_plan_changeset/1 puts the task at Plan and clears what belonged to its work" do
    now = DateTime.utc_now()

    task = %Task{
      stage: :finalize,
      pr_number: 212,
      pr_url: "https://github.com/org/repo/pull/212",
      pr_is_draft: false,
      setup_finished_at: now,
      marked_ready_at: now,
      marked_ready_by_id: "usr_ready",
      base_behind: true,
      base_conflicts: ["lib/a.ex"],
      base_checked_at: now,
      merge_started_at: now,
      merge_error: "Refused",
      merge_error_at: now,
      merge_sha: "abc",
      branch_name: "dsc-1-kept"
    }

    assert %Task{
             stage: :plan,
             pr_number: nil,
             pr_url: nil,
             pr_is_draft: nil,
             setup_finished_at: nil,
             marked_ready_at: nil,
             marked_ready_by_id: nil,
             base_behind: false,
             base_conflicts: [],
             base_checked_at: nil,
             merge_started_at: nil,
             merge_error: nil,
             merge_error_at: nil,
             merge_sha: nil,
             branch_name: "dsc-1-kept"
           } = task |> Task.return_to_plan_changeset() |> Ecto.Changeset.apply_changes()
  end

  test "stages/0 keeps every stage a row could have been written with" do
    assert :plan in Task.stages()
    refute :product in Task.stages()
    assert :merged in Task.stages()
    refute :debugger in Task.stages()
  end

  test "stage_label/1 names each stage" do
    assert Enum.map(Task.stages(), &Task.stage_label/1) == [
             "Plan",
             "Custom stage",
             "Implement",
             "Review",
             "Finalize",
             "Merged",
             "Split"
           ]

    assert is_nil(Task.stage_label(:nonsense))
  end

  test "role_stage/1 names the Review lead for Review and Finalize and every other stage's own role" do
    assert Enum.map(Task.stages(), &Task.role_stage/1) == [
             :plan,
             :custom,
             :engineer,
             :review_lead,
             :review_lead,
             :merged,
             :split
           ]
  end

  test "stage_run/1 is the latest run at the task's stage, or at Review a check since its lead that is not done", %{
    project: project,
    task: task,
    role: role
  } do
    now = DateTime.utc_now()
    {:ok, lead} = Roles.get_role(project_id: project.id, stage: :review_lead)
    {:ok, qa} = Roles.get_role(project_id: project.id, stage: :qa)
    {:ok, demo} = Roles.get_role(project_id: project.id, stage: :demo)
    {:ok, reviewer} = Roles.get_role(project_id: project.id, stage: :review)

    {:ok, plan_run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :finished, started_at: now})

    {:ok, last_round} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: lead.id,
        status: :finished,
        started_at: DateTime.shift(now, hour: -2)
      })

    {:ok, retried} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: lead.id,
        status: :finished,
        started_at: DateTime.shift(now, hour: -1)
      })

    {:ok, checking} = Pipeline.create_run(%{task_id: task.id, role_id: qa.id, status: :running, started_at: now})
    {:ok, recording} = Pipeline.create_run(%{task_id: task.id, role_id: demo.id, status: :running, started_at: now})

    {:ok, earlier_review} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: reviewer.id,
        status: :finished,
        started_at: DateTime.shift(now, hour: -3)
      })

    {:ok, failed} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: reviewer.id,
        status: :finished,
        error: "No report.",
        started_at: now
      })

    runs = Repo.preload([plan_run, last_round, retried, recording, earlier_review], :role)
    [checking, failed] = Repo.preload([checking, failed], :role)

    assert Task.stage_run(%{task | runs: []}) == nil
    assert Task.stage_run(%{task | runs: runs}).id == plan_run.id
    assert Task.stage_run(%{task | stage: :review, runs: runs}).id == retried.id
    assert Task.stage_run(%{task | stage: :review, runs: [checking | runs]}).id == checking.id
    assert Task.stage_run(%{task | stage: :review, runs: [failed | runs]}).id == failed.id
    assert Task.stage_run(%{task | stage: :review, runs: [failed, checking | runs]}).id == checking.id
    assert Task.stage_run(%{task | stage: :review, runs: [failed]}).id == failed.id
    done = %{checking | status: :finished, stage_outcome: :done}
    assert Task.stage_run(%{task | stage: :review, runs: [done | runs]}).id == retried.id
    assert Task.stage_run(%{task | stage: :finalize, runs: [checking | runs]}).id == retried.id
  end

  test "qa_picture_key/2 keeps a QA picture under the task's QA folder in the bucket", %{task: task} do
    assert Task.qa_picture_key(task, "ios/screens/home/1.jpg") == "tasks/#{task.id}/qa/ios/screens/home/1.jpg"
  end

  test "cast_stage/1 takes an atom or a string and refuses anything else" do
    assert Task.cast_stage(:plan) == {:ok, :plan}
    assert Task.cast_stage(:product) == :error
    assert Task.cast_stage("merged") == {:ok, :merged}
    assert Task.cast_stage(:nonsense) == :error
    assert Task.cast_stage("nonsense") == :error
    assert Task.cast_stage(123) == :error
  end

  test "a child builds only on the children before it", %{task: task} do
    assert %{valid?: true} = Task.changeset(task, %{split_position: 3, builds_on: [1, 2]})

    assert %{builds_on: ["must name only earlier children"]} =
             errors_on(Task.changeset(task, %{split_position: 2, builds_on: [2]}))

    assert %{builds_on: ["must name only earlier children"]} =
             errors_on(Task.changeset(task, %{split_position: 2, builds_on: [3]}))

    assert %{builds_on: ["must name only earlier children"]} =
             errors_on(Task.changeset(task, %{split_position: 2, builds_on: [0]}))

    assert %{split_position: ["must be greater than 0"]} = errors_on(Task.changeset(task, %{split_position: 0}))
  end

  test "finalize_state/1 reads unready, ready, merging, refused and merged off the task" do
    now = DateTime.utc_now()

    assert Task.finalize_state(%Task{stage: :finalize}) == :not_ready
    assert Task.finalize_state(%Task{stage: :finalize, marked_ready_at: now}) == :ready
    assert Task.finalize_state(%Task{stage: :finalize, marked_ready_at: now, merge_started_at: now}) == :merging
    assert Task.finalize_state(%Task{marked_ready_at: now, merge_started_at: now, merge_error: "Conflict"}) == :merging
    assert Task.finalize_state(%Task{stage: :finalize, marked_ready_at: now, merge_error: "Conflict"}) == :refused
    assert Task.finalize_state(%Task{stage: :merged, marked_ready_at: now, merged_at: now}) == :merged
  end

  test "finalize_state/1 reads a merge started over a minute ago as abandoned" do
    stale = DateTime.shift(DateTime.utc_now(), second: -61)

    assert Task.finalize_state(%Task{marked_ready_at: stale, merge_started_at: stale}) == :ready
    assert Task.finalize_state(%Task{marked_ready_at: stale, merge_started_at: stale, merge_error: "No"}) == :refused
  end

  test "a task at a custom stage is worked by that stage's role and not by Engineer's, and names the stage" do
    engineer = %Role{stage: :engineer}
    license = %Role{custom_stage: "License check"}
    prompt = %IssueStage{stage: :custom, name: "License check", prompt: "Check each license."}
    task = %Task{stage: :custom, custom_stage: "License check", issue: %Issue{stages: [prompt]}}

    assert Task.works_stage?(task, license)
    refute Task.works_stage?(task, engineer)
    refute Task.works_stage?(task, %Role{custom_stage: "Missing strings"})
    assert Task.works_stage?(%Task{stage: :engineer}, engineer)
    refute Task.works_stage?(%Task{stage: :engineer}, license)
    assert Task.works_stage?(%Task{stage: :review}, %Role{stage: :review_lead})

    assert Task.current_stage(task) == {:custom, "License check"}
    assert Task.current_stage(%Task{stage: :review}) == :review
    assert Task.custom_stage(task) == prompt
    assert Task.custom_stage(%Task{stage: :engineer}) == nil
    assert Task.stage_label(task) == "License check"
    assert Task.stage_label(%Task{stage: :engineer}) == "Implement"
    assert Task.stage_label({:custom, "License check"}) == "License check"
  end

  test "a custom stage needs its name, and any other stage drops the name of one it left", %{task: task} do
    assert %{custom_stage: ["can't be blank"]} = errors_on(Task.changeset(task, %{stage: :custom}))

    {:ok, licensed} = task |> Task.changeset(%{stage: :custom, custom_stage: "License check"}) |> Repo.update()

    assert {:ok, %Task{stage: :review, custom_stage: nil}} =
             licensed |> Task.changeset(%{stage: :review}) |> Repo.update()
  end

  test "a task's platforms: the hardest goes to the Mac, web's folders are where they always were" do
    task = %Task{scratch_path: "/s", platforms: [:android, :web], sandbox_platform: nil}

    assert Task.platforms() == [:ios, :android, :web]
    assert Task.hardest_platform([:web, :android]) == :android
    assert Task.hardest_platform([]) == :web
    assert Task.sandbox_platform(task) == :web
    assert Task.sandbox_platform(%{task | sandbox_platform: :ios}) == :ios
    assert Task.ordered_platforms(task) == [:web, :android]
    assert Task.platform_folder(task, "qa", nil) == "/s/qa"
    assert Task.platform_folder(task, "qa", :web) == "/s/qa"
    assert Task.platform_folder(task, "demo", :ios) == "/s/demo/ios"
  end
end
