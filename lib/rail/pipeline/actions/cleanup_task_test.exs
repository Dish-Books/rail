defmodule Rail.Pipeline.Actions.CleanupTaskTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  import Rail.Pipeline.Utils.BuildTask

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DiffComment
  alias Rail.Pipeline.Schemas.FindingComment
  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Pipeline.Schemas.ScreenComment
  alias Rail.Pipeline.Schemas.StageOutput
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Roles
  alias Rail.Users

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :remove_task_checkout, fn _project, _task -> :ok end)

    {:ok, engineer_role} = Roles.get_role(project_id: project.id, stage: :engineer)

    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Cleanup Task Issue"})

    {:ok, task} = Pipeline.create_task(issue, :plan)

    %{project: project, issue: issue, task: task, engineer_role: engineer_role}
  end

  test "refuses to clean up while the stage's run is still working", %{
    task: task,
    engineer_role: engineer_role
  } do
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer})

    {:ok, _running} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: engineer_role.id,
        status: :running,
        started_at: DateTime.utc_now()
      })

    assert {:error, :task_busy} = Pipeline.cleanup_task(task)
  end

  test "refuses to clean up while the curator is mid-turn", %{project: project, task: task} do
    {:ok, curator} = Roles.get_role(project_id: project.id, stage: :curator)
    {:ok, task} = Pipeline.update_task(task, %{stage: :merged, merged_at: DateTime.utc_now()})

    {:ok, _reading} =
      Pipeline.create_run(%{task_id: task.id, role_id: curator.id, status: :running, started_at: DateTime.utc_now()})

    assert {:error, :task_busy} = Pipeline.cleanup_task(task)
  end

  describe "a split parent" do
    setup %{project: project} do
      {:ok, parent_issue} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Work on CLT-10"})
      {:ok, parent} = Pipeline.create_task(parent_issue, :split)
      parent = Repo.preload(parent, [:issue, :project])

      children =
        for {{identifier, builds_on}, number} <- Enum.with_index([{"CLT-11", []}, {"CLT-12", [1]}], 1) do
          attrs = %{origin: :form, title: "Child #{identifier}", parent: parent_issue}
          {:ok, issue} = Issues.create_issue(system_scope(), project, attrs)

          {:ok, child} =
            issue.project
            |> build_task(issue, %{stage: :engineer, split_position: number, builds_on: builds_on})
            |> Ecto.Changeset.put_change(:parent_task_id, parent.id)
            |> Repo.insert()

          Repo.preload(child, [:issue, :project])
        end

      for child <- children, do: File.mkdir_p!(child.scratch_path)

      %{parent: parent, children: children}
    end

    test "takes every child with it", %{parent: parent, children: children} do
      assert {:ok, %Task{cleaned_up_at: %DateTime{}}} = Pipeline.cleanup_task(parent)

      for child <- children do
        assert %Task{cleaned_up_at: %DateTime{}} = Repo.reload!(child)
        refute File.exists?(child.scratch_path)
      end
    end

    test "deletes its own and its children's unsent diff, screen and finding comments, and keeps the sent ones", %{
      parent: parent,
      children: [first, _second]
    } do
      {:ok, ada} =
        Users.register_oauth_user(%{
          github_id: "gh_clt_ada",
          login: "ada-cleanup-task",
          email: "ada-cleanup-task@example.com"
        })

      ada = user_scope(user: ada)
      {:ok, %{id: first_id} = first} = Pipeline.update_task(first, %{stage: :review})
      Req.Test.stub(Rail.Storage.Clients.ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

      {:ok, _shot} =
        Pipeline.save_screen(first, %{key: "toolbar", label: "Toolbar", file: "screens/toolbar/1.jpg", picture: "jpeg"})

      diff = %{path: "lib/a.ex", line_kind: :added, line: 1, line_text: "x", filter: :branch, body: "Name it."}

      {:ok, _unsent} = Pipeline.create_diff_comment(ada, parent, diff)
      {:ok, _unsent} = Pipeline.create_diff_comment(ada, first, diff)
      {:ok, %{id: sent_diff_id}} = Pipeline.create_diff_comment(ada, first, diff)
      {:ok, _unsent} = Pipeline.create_screen_comment(ada, first, %{"key" => "toolbar", "body" => "Fold it."})
      {:ok, %{id: sent_screen_id}} = Pipeline.create_screen_comment(ada, first, %{"key" => "toolbar", "body" => "Sent."})
      Repo.update_all(from(c in DiffComment, where: c.id == ^sent_diff_id), set: [status: :sent])
      Repo.update_all(from(c in ScreenComment, where: c.id == ^sent_screen_id), set: [status: :sent])
      Phoenix.PubSub.subscribe(Rail.PubSub, "diff_comments:#{first.id}")
      Phoenix.PubSub.subscribe(Rail.PubSub, "screen_comments:#{first.id}:#{ada.user.id}")

      {:ok, finding} =
        Pipeline.save_finding(first, %{
          key: "nil-crash",
          kind: :code,
          raised_by: :code_reviewer,
          title: "Nil crashes the page",
          problem: "It crashes.",
          file: "lib/a.ex",
          line: 3,
          fix: "Guard it.",
          why: "It crashes.",
          rule: "Every caller handles nil.",
          severity: :major,
          recommendation: :fix,
          places: [%{file: "lib/a.ex", line: 3}],
          evidence: [%{name: "range", kind: :code, file: "lib/a.ex", line: 3}]
        })

      on_finding = %{"finding_id" => finding.id, "piece" => "fix"}
      {:ok, _unsent} = Pipeline.create_finding_comment(ada, first, Map.put(on_finding, "body", "Higher."))
      {:ok, %{id: sent_finding_id}} = Pipeline.create_finding_comment(ada, first, Map.put(on_finding, "body", "Sent."))
      Repo.update_all(from(c in FindingComment, where: c.id == ^sent_finding_id), set: [status: :sent])
      Phoenix.PubSub.subscribe(Rail.PubSub, "finding_comments:#{first.id}:#{ada.user.id}")

      assert {:ok, %Task{}} = Pipeline.cleanup_task(parent)

      assert [%DiffComment{id: ^sent_diff_id}] = Repo.all(DiffComment)
      assert [%ScreenComment{id: ^sent_screen_id}] = Repo.all(ScreenComment)
      assert [%FindingComment{id: ^sent_finding_id}] = Repo.all(FindingComment)
      assert [] = Repo.all(Screen)
      assert_enqueued(worker: Rail.Pipeline.Workers.DeleteObjects, args: %{prefixes: ["tasks/#{first_id}/"]})
      assert_received {:diff_comments_changed, ^first_id}
      assert_received {:screen_comments_changed, ^first_id}
      assert_received {:finding_comments_changed, ^first_id}
    end

    test "is refused, and cleans nothing, while a child is still working", %{
      parent: parent,
      children: [first, second],
      engineer_role: engineer_role
    } do
      {:ok, _running} =
        Pipeline.create_run(%{
          task_id: second.id,
          role_id: engineer_role.id,
          status: :running,
          started_at: DateTime.utc_now()
        })

      assert {:error, :task_busy} = Pipeline.cleanup_task(parent)

      for task <- [parent, first, second], do: assert(%Task{cleaned_up_at: nil} = Repo.reload!(task))
    end
  end

  test "a cleaned-up task tells whoever is watching the pipeline", %{task: %Task{id: task_id} = task} do
    Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")

    assert {:ok, %Task{cleaned_up_at: %DateTime{}}} = Pipeline.cleanup_task(task)
    assert_received {:pipeline_changed, ^task_id}
  end

  test "cleans up the task's checkout and scratch directory", %{project: %{id: project_id}, task: task} do
    checkout_path = Path.join(System.tmp_dir!(), "rail_cleanup_wt_#{System.unique_integer([:positive])}")
    scratch_dir = Path.join(System.tmp_dir!(), "rail_cleanup_scratch_#{System.unique_integer([:positive])}")
    File.mkdir_p!(scratch_dir)
    File.write!(Path.join(scratch_dir, "scratch.txt"), "temporary content")

    {:ok, %Task{} = task} =
      Pipeline.update_task(task, %{
        stage: :merged,
        branch_name: "cleanup-branch",
        checkout_path: checkout_path,
        scratch_path: scratch_dir
      })

    expect(Git, :remove_task_checkout, fn %{id: ^project_id},
                                          %Task{checkout_path: ^checkout_path, branch_name: "cleanup-branch"} ->
      :ok
    end)

    assert {:ok, %Task{checkout_path: ^checkout_path}} = Pipeline.cleanup_task(task)

    refute File.exists?(scratch_dir)
  end

  test "deletes the reports, Review passes, fix plan, stage outputs and QA checklists its agents saved", %{task: task} do
    put_report(task, :engineer, "Guarded the nil.")
    put_review(task, [%{round: 1, saved_at: DateTime.utc_now()}])
    put_fix_plan(task, %{round: 1, plan: "Guard nil."})
    put_stage_output(task, 1, "License check", "All MIT.")
    put_qa_checklist(task, [%{key: "filters", title: "Filters narrow the list"}], :ios)

    assert {:ok, %Task{}} = Pipeline.cleanup_task(task)

    assert [] = Pipeline.read_reports(task)
    assert [] = Pipeline.read_review(task)
    assert Pipeline.read_fix_plan(task) == nil
    assert {:error, :qa_checklist_not_found} = Pipeline.read_qa_checklist(task, :ios)
    assert [] = Repo.all(from(o in StageOutput, where: o.task_id == ^task.id))
  end

  test "keeps the task as history but frees its issue to be started again", %{task: task, issue: issue} do
    assert {:ok, %Task{cleaned_up_at: %DateTime{}}} = Pipeline.cleanup_task(task)

    assert {:ok, %Task{cleaned_up_at: %DateTime{}}} = Pipeline.get_task(task.id)
    assert {:ok, %Task{id: new_id, cleaned_up_at: nil}} = Pipeline.create_task(issue, :plan)
    refute new_id == task.id
    assert %{task: %Task{id: ^new_id}} = Repo.preload(issue, :task, force: true)
  end

  test "handles cleanup gracefully when checkout_path is already nil", %{project: project, task: _task} do
    {:ok, issue_8709} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Task 8709"})

    {:ok, task} = Pipeline.create_task(issue_8709, :plan)

    {:ok, task} =
      Pipeline.update_task(task, %{
        stage: :merged,
        branch_name: "removed-worktree",
        checkout_path: "/tmp/rail-removed-worktree"
      })

    assert {:ok, %Task{}} = Pipeline.cleanup_task(task)
  end

  test "a task already cleaned up keeps the time it was", %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Task cleaned twice"})

    {:ok, task} = Pipeline.create_task(issue, :plan)
    {:ok, task} = Pipeline.update_task(task, %{stage: :merged})

    assert {:ok, %Task{cleaned_up_at: %DateTime{} = first}} = Pipeline.cleanup_task(task)
    assert {:ok, %Task{cleaned_up_at: ^first}} = Pipeline.cleanup_task(Repo.reload!(task))
  end
end
