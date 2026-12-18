defmodule Rail.Pipeline.Actions.ReadCommentVersionsTest do
  use Rail.DataCase, async: true

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DocumentVersion
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Roles
  alias Rail.Users

  @plan """
  ## Implementation plan

  ### Approach

  One module decides.

  ### Decisions

  - Decision: one module changes.

  ### Changes

  #### `lib/rail.ex`

  Decides.

  Why: it is where the change goes.

  ```elixir sketch
  def go, do: :ok
  ```

  ### Acceptance criteria

  - 1: `lib/rail.ex`

  ### Verification

  - `lib/rail_test.exs`: covers it.
  """

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :plan)

    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Comment versions"})

    {:ok, task} = Pipeline.create_task(issue, :plan)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        stage_outcome: :done,
        conversation_id: "sess_read_comment_versions",
        started_at: DateTime.utc_now()
      })

    {:ok, ada} =
      Users.register_oauth_user(%{github_id: "gh_rcv_ada", login: "ada-rcv", email: "ada-rcv@example.com"})

    {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Recordings", description: "Recordings open blank."})
    {:ok, _plan} = Pipeline.save_plan(task, %{plan: @plan})

    attrs = %{
      target: :plan,
      element_kind: :paragraph,
      element_label: "Paragraph 1",
      element_occurrence: 1,
      element_text: "One module decides.",
      body: "Which module?"
    }

    %{task: task, run: run, ada: user_scope(user: ada), attrs: attrs}
  end

  test "a sent comment reads the version it was left on, and the first save after it was sent that changed its document",
       %{task: task, run: run, ada: ada, attrs: attrs} do
    {:ok, %PlanComment{document_version_id: shown_id} = comment} = Pipeline.create_plan_comment(ada, run, attrs)
    {:ok, _between} = Pipeline.save_plan(task, %{plan: String.replace(@plan, "Decides.", "Decides first.")})
    comment = comment |> Ecto.Changeset.change(status: :sent, updated_at: DateTime.utc_now()) |> Repo.update!()

    assert %{shown: %DocumentVersion{id: ^shown_id, target: :plan, text: "## Implementation plan" <> _rest}, after: nil} =
             Pipeline.read_comment_versions(ada, comment)

    revised = @plan |> String.replace("One module decides.", "The tray decides.") |> String.trim()
    {:ok, _same} = Pipeline.save_plan(task, %{plan: String.replace(@plan, "Decides.", "Decides first.")})
    {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Recordings play"})
    {:ok, _revised} = Pipeline.save_plan(task, %{plan: revised})
    {:ok, _later} = Pipeline.save_plan(task, %{plan: @plan})

    assert %{shown: %DocumentVersion{id: ^shown_id}, after: %DocumentVersion{target: :plan, text: ^revised}} =
             Pipeline.read_comment_versions(ada, comment)
  end

  test "a queued comment reads its versions as a sent one does", %{run: run, ada: ada, attrs: attrs} do
    {:ok, comment} = Pipeline.create_plan_comment(ada, run, attrs)
    comment = comment |> Ecto.Changeset.change(status: :queued, updated_at: DateTime.utc_now()) |> Repo.update!()

    assert %{shown: %DocumentVersion{target: :plan}, after: nil} = Pipeline.read_comment_versions(ada, comment)
  end

  test "an unsent comment, or one left on no version, reads nil", %{task: task, run: run, ada: ada, attrs: attrs} do
    Repo.delete_all(from v in DocumentVersion, where: v.task_id == ^task.id)
    {:ok, %PlanComment{document_version_id: nil} = older} = Pipeline.create_plan_comment(ada, run, attrs)
    older = older |> Ecto.Changeset.change(status: :sent) |> Repo.update!()
    assert Pipeline.read_comment_versions(ada, older) == nil

    {:ok, _saved} = Pipeline.save_plan(task, %{plan: String.replace(@plan, "Decides.", "Decides first.")})
    {:ok, %PlanComment{document_version_id: "dvr_" <> _id} = unsent} = Pipeline.create_plan_comment(ada, run, attrs)
    assert Pipeline.read_comment_versions(ada, unsent) == nil
  end

  test "a next round's plan comment counts only saves of its own round, and an output comment only its stage's", %{
    task: task,
    ada: ada
  } do
    %{id: shown_id} =
      task |> DocumentVersion.changeset(%{target: :fix_plan, round: 1, fields: %{plan: "Guard nil."}}) |> Repo.insert!()

    sent_at = DateTime.utc_now()
    comment = %PlanComment{task_id: task.id, status: :sent, document_version_id: shown_id, updated_at: sent_at}
    {:ok, _round_2} = task |> DocumentVersion.changeset(%{target: :fix_plan, round: 2, fields: %{}}) |> Repo.insert()

    assert %{shown: %DocumentVersion{id: ^shown_id}, after: nil} = Pipeline.read_comment_versions(ada, comment)

    %{id: after_id} =
      task |> DocumentVersion.changeset(%{target: :fix_plan, round: 1, fields: %{plan: "Guard."}}) |> Repo.insert!()

    assert %{after: %DocumentVersion{id: ^after_id}} = Pipeline.read_comment_versions(ada, comment)

    %{id: output_id} =
      task |> DocumentVersion.changeset(%{target: :output, custom_stage: "License check", text: "MIT."}) |> Repo.insert!()

    output = %{comment | document_version_id: output_id, updated_at: DateTime.utc_now()}

    {:ok, _other} =
      task |> DocumentVersion.changeset(%{target: :output, custom_stage: "Threat", text: "x"}) |> Repo.insert()

    assert %{after: nil} = Pipeline.read_comment_versions(ada, output)
  end
end
