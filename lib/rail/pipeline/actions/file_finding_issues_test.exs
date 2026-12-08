defmodule Rail.Pipeline.Actions.FileFindingIssuesTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Finding

  setup %{project: project} do
    {:ok, %{id: reviewed_id} = issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "File Finding Issues"})

    {:ok, task} = Pipeline.create_task(issue, :review)
    task = Repo.preload(task, [:issue, :project])
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    attrs = %{
      kind: :screen,
      raised_by: :explorer,
      problem: "It overflows.",
      screen: "Task page, header",
      steps: ["Open a task"],
      fix: "Truncate it.",
      why: "It predates this branch.",
      rule: "Nothing overflows at 1280px.",
      severity: :minor,
      recommendation: :skip,
      places: [%{screen: "Task page, header"}],
      evidence: [%{name: "note", kind: :note, text: "Seen at 1280px."}]
    }

    {:ok, first} = Pipeline.save_finding(task, Map.merge(attrs, %{key: "branch-overflow", title: "The branch overflows"}))
    {:ok, second} = Pipeline.save_finding(task, Map.merge(attrs, %{key: "resort", title: "The list re-sorts"}))
    {:ok, %{round: 1}} = Pipeline.save_review(task)
    {:ok, first} = Pipeline.decide_finding(system_scope(), first, :new_issue)
    {:ok, second} = Pipeline.decide_finding(system_scope(), second, :new_issue)

    %{task: task, first: first, second: second, reviewed_id: reviewed_id}
  end

  test "files one issue per finding, oldest first, each naming the reviewed ticket, and a second filing files none", %{
    task: %{id: task_id} = task,
    first: first,
    second: second,
    reviewed_id: reviewed_id
  } do
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")

    assert {:ok,
            [
              %Finding{
                key: "branch-overflow",
                issue: %{
                  identifier: "TST-" <> _first,
                  number: first_number,
                  title: "The branch overflows",
                  state: :todo,
                  origin: :review,
                  origin_issue_id: ^reviewed_id
                }
              },
              %Finding{
                key: "resort",
                issue: %{number: second_number, title: "The list re-sorts", state: :todo, origin_issue_id: ^reviewed_id}
              }
            ]} = Pipeline.file_finding_issues(system_scope(), task, [second, first])

    assert first_number < second_number
    assert_received {:output_saved, ^task_id}

    assert {:ok, []} = Pipeline.file_finding_issues(system_scope(), task, [first, second])
    refute_received {:output_saved, ^task_id}
  end

  test "a refusal stops the filing there, and the issue already filed stays", %{
    task: %{id: task_id} = task,
    first: %{id: first_id} = first,
    second: %{id: second_id} = second
  } do
    expect(Issues, :create_issue, fn scope, project, attrs ->
      call_original(Issues, :create_issue, [scope, project, attrs])
    end)

    expect(Issues, :create_issue, fn _scope, _project, _attrs -> {:error, %Ecto.Changeset{}} end)
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")

    assert {:error, {:issue_not_filed, "The list re-sorts"}, [%Finding{id: ^first_id}]} =
             Pipeline.file_finding_issues(system_scope(), task, [first, second])

    assert_received {:output_saved, ^task_id}
    assert %Finding{issue_id: "iss" <> _id} = Repo.get!(Finding, first_id)
    assert %Finding{decision: :new_issue, issue_id: nil} = Repo.get!(Finding, second_id)
  end

  test "a refusal with nothing filed says nothing to the page", %{task: %{id: task_id} = task, second: second} do
    expect(Issues, :create_issue, fn _scope, _project, _attrs -> {:error, %Ecto.Changeset{}} end)
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")

    assert {:error, {:issue_not_filed, "The list re-sorts"}, []} =
             Pipeline.file_finding_issues(system_scope(), task, [second])

    refute_received {:output_saved, ^task_id}
  end

  test "a finding whose title an unfinished ticket already has is linked to that ticket and files none", %{
    project: project,
    task: task,
    first: %{id: first_id} = first
  } do
    {:ok, %{id: tracked_id}} =
      Issues.create_issue(system_scope(), project, %{
        title: "the branch overflows ",
        description: "Filed by hand",
        origin: :form
      })

    reject(&Issues.create_issue/3)

    assert {:ok, [%Finding{id: ^first_id, issue: %{id: ^tracked_id}}]} =
             Pipeline.file_finding_issues(system_scope(), task, [first])

    assert %Finding{issue_id: ^tracked_id} = Repo.get!(Finding, first_id)
  end

  test "a finished ticket with the same title does not stop a new one being filed", %{
    project: project,
    task: task,
    first: first
  } do
    {:ok, done} =
      Issues.create_issue(system_scope(), project, %{title: "The branch overflows", description: "Done", origin: :form})

    done |> Ecto.Changeset.change(state: :done) |> Repo.update!()

    assert {:ok, [%Finding{issue: %{id: filed_id, title: "The branch overflows"}}]} =
             Pipeline.file_finding_issues(system_scope(), task, [first])

    refute filed_id == done.id
  end

  test "the ticket is filed under the change the finding names", %{task: task, first: first} do
    first = first |> Ecto.Changeset.change(issue_title: "The branch name truncates in the header") |> Repo.update!()

    assert {:ok, [%Finding{issue: %{title: "The branch name truncates in the header"}}]} =
             Pipeline.file_finding_issues(system_scope(), task, [first])
  end
end
