defmodule Rail.Issues.Actions.ChangeIssueTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  import Rail.Pipeline.Utils.BuildTask

  alias Rail.Initiatives
  alias Rail.Issues
  alias Rail.Issues.Schemas.Cycle
  alias Rail.Issues.Schemas.Issue
  alias Rail.Issues.Schemas.IssueRelation
  alias Rail.Issues.Workers.SyncIssue
  alias Rail.Pipeline
  alias Rail.Projects
  alias Rail.Users

  setup do
    key = "Chg#{System.unique_integer([:positive])}"

    {:ok, local} =
      Projects.create_project(system_scope(), %{
        name: "Changed here",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        clone_path: "/tmp/#{key}"
      })

    {:ok, teammate} =
      Users.register_oauth_user(%{github_id: "gh_#{key}", login: "Mate_#{key}", email: "#{key}@example.com"})

    teammate = teammate |> Ecto.Changeset.change(project_ids: [local.id]) |> Repo.update!()

    # Cycle 1 runs Nov 10 to 23, and the cycles after it follow.
    :ok = Issues.close_cycle_day(~D[2026-11-10])
    stub(Date, :utc_today, fn -> ~D[2026-11-12] end)

    {:ok, issue} = Issues.create_issue(system_scope(), local, %{title: "Change me"})
    {:ok, other} = Issues.create_issue(system_scope(), local, %{title: "Another"})
    cycles = Repo.all(from(c in Cycle, where: c.project_id == ^local.id, order_by: c.number))

    %{
      local: local,
      teammate: teammate,
      issue: issue,
      other: other,
      cycles: cycles,
      scope: Rail.Scope.for_user(teammate)
    }
  end

  test "an unknown status with a good title writes nothing", %{issue: %Issue{id: id} = issue, scope: scope} do
    assert {:error, {:invalid, :status, "is not one of: " <> names}} =
             Issues.change_issue(scope, issue, %{title: "Renamed", status: "Shipped"})

    assert names =~ "In Progress"
    assert %Issue{title: "Change me"} = Repo.get!(Issue, id)
  end

  test "sets the text, priority, estimate, parent, status, cycle, assignee and blockers, and open pages hear it", %{
    issue: %Issue{id: id} = issue,
    other: %Issue{id: other_id, identifier: other_identifier},
    teammate: %{id: teammate_id, login: login},
    cycles: [%{id: first_id}, %{id: second_id} | _later],
    scope: scope
  } do
    assert {:ok,
            %Issue{
              id: ^id,
              title: "Renamed",
              description: "Why",
              priority: :high,
              estimate: 3,
              parent_id: ^other_id,
              state: :in_progress,
              cycle_id: ^second_id,
              owner_user_id: ^teammate_id
            }} =
             Issues.change_issue(scope, issue, %{
               title: "Renamed",
               description: "Why",
               priority: "high",
               estimate: 3,
               parent: String.downcase(other_identifier),
               status: "in progress",
               cycle: "next",
               assignee: String.upcase(login),
               blocked_by: [other_identifier]
             })

    assert [%IssueRelation{blocker_issue_id: ^other_id}] =
             Repo.all(from(r in IssueRelation, where: r.blocked_issue_id == ^id))

    # The assignee reaches open pages through the sync job, as the issue page's own assign does.
    [job] = all_enqueued(worker: SyncIssue, args: %{issue_id: id})
    Phoenix.PubSub.subscribe(Rail.PubSub, "issues")
    assert :ok = perform_job(SyncIssue, job.args)
    assert_receive {:issue_changed, ^id}

    assert {:ok, %Issue{cycle_id: ^first_id, owner_user_id: nil, parent_id: nil}} =
             Issues.change_issue(scope, issue, %{cycle: "current", assignee: "", parent: ""})

    assert {:ok, %Issue{cycle_id: ^second_id, owner_user_id: ^teammate_id}} =
             Issues.change_issue(scope, issue, %{cycle: 2, assignee: "me"})

    assert {:ok, %Issue{cycle_id: nil}} = Issues.change_issue(scope, issue, %{cycle: "None", blocked_by: []})
    assert [] = Repo.all(from(r in IssueRelation, where: r.blocked_issue_id == ^id))
  end

  test "each field that does not resolve is refused before anything is written", %{
    issue: %Issue{id: id, identifier: identifier} = issue,
    other: other,
    scope: scope
  } do
    :ok = Issues.block_issue(scope, issue, other)

    for {attrs, field} <- [
          {%{status: 3}, :status},
          {%{cycle: "later"}, :cycle},
          {%{cycle: 1_000}, :cycle},
          {%{initiative: "Nothing by that name"}, :initiative},
          {%{initiative: 7}, :initiative},
          {%{assignee: "nobody_here"}, :assignee},
          {%{assignee: 7}, :assignee},
          {%{parent: identifier}, :parent},
          {%{parent: "TST-1"}, :parent},
          {%{blocked_by: ["#{identifier |> String.split("-") |> hd()}-999999"]}, :blocked_by},
          {%{blocked_by: [other.identifier]}, :blocked_by},
          {%{blocked_by: [42]}, :blocked_by},
          {%{blocked_by: "#{other.identifier}"}, :blocked_by}
        ] do
      assert {:error, {:invalid, ^field, message}} =
               Issues.change_issue(scope, %{issue | title: "stale"}, Map.put(attrs, :title, "Renamed"))

      assert byte_size(message) > 0
    end

    assert {:error, %Ecto.Changeset{}} = Issues.change_issue(scope, issue, %{title: " ", priority: "soon"})
    assert %Issue{title: "Change me"} = Repo.get!(Issue, id)
    assert {:ok, %Issue{title: "Change me"}} = Issues.change_issue(scope, issue, %{})
  end

  test "sets an initiative of the ticket's project by name, and empty takes it out", %{
    local: local,
    issue: %Issue{id: id} = issue,
    scope: scope
  } do
    {:ok, %{id: initiative_id}} =
      Initiatives.create_initiative(system_scope(), [local], %{name: "Credo exclusions #{local.key}"})

    assert {:ok, %Issue{id: ^id, initiative_id: ^initiative_id}} =
             Issues.change_issue(scope, issue, %{initiative: " credo exclusions #{String.downcase(local.key)} "})

    assert {:ok, %Issue{initiative_id: nil}} = Issues.change_issue(scope, issue, %{initiative: ""})
  end

  test "an initiative not in the ticket's project names the project's own, and a good title with it writes nothing",
       %{local: local, issue: %Issue{id: id} = issue, scope: scope} do
    {:ok, _ours} = Initiatives.create_initiative(system_scope(), [local], %{name: "Credo exclusions #{local.key}"})

    {:ok, elsewhere} =
      Projects.create_project(system_scope(), %{
        name: "Elsewhere",
        github_repo: "example/#{local.key}-else",
        github_installation_id: 1,
        key: "#{local.key}X",
        default_branch: "main",
        clone_path: "/tmp/#{local.key}-else"
      })

    {:ok, _theirs} = Initiatives.create_initiative(system_scope(), [elsewhere], %{name: "Payroll v2 #{elsewhere.key}"})

    message = "is not one in #{local.key}: Credo exclusions #{local.key}"

    assert {:error, {:invalid, :initiative, ^message}} =
             Issues.change_issue(scope, issue, %{title: "Renamed", initiative: "Payroll v2 #{elsewhere.key}"})

    assert %Issue{title: "Change me", initiative_id: nil} = Repo.get!(Issue, id)
  end

  test "a write that fails after others says which were saved, and a first failure is its own error", %{
    local: local,
    issue: parent_issue,
    scope: scope
  } do
    {:ok, parent} = Pipeline.create_task(parent_issue, :split)
    {:ok, %Issue{id: id} = child} = Issues.create_issue(system_scope(), local, %{title: "A part", parent: parent_issue})

    local
    |> build_task(child, %{stage: :engineer, split_position: 1, builds_on: []})
    |> Ecto.Changeset.put_change(:parent_task_id, parent.id)
    |> Repo.insert!()

    assert {:error, {:partly_saved, [:title], [:assignee], :split_child}} =
             Issues.change_issue(scope, child, %{title: "Renamed", assignee: "me"})

    assert %Issue{title: "Renamed", owner_user_id: nil} = Repo.get!(Issue, id)
    assert {:error, :split_child} = Issues.change_issue(scope, child, %{assignee: "me"})
  end

  test "blockers naming the ticket itself write nothing, and its blockers stay", %{
    local: local,
    issue: %Issue{id: id, identifier: identifier} = issue,
    other: %Issue{id: other_id} = other,
    scope: scope
  } do
    {:ok, %Issue{id: second_id} = second} = Issues.create_issue(system_scope(), local, %{title: "Second"})
    {:ok, third} = Issues.create_issue(system_scope(), local, %{title: "Third"})
    {:ok, %Issue{}} = Issues.set_blockers(scope, issue, [other, second])

    assert {:error, {:invalid, :blocked_by, "names this ticket itself: " <> ^identifier}} =
             Issues.change_issue(scope, issue, %{blocked_by: [third.identifier, identifier]})

    assert Enum.sort([other_id, second_id]) ==
             Enum.sort(Repo.all(from(r in IssueRelation, where: r.blocked_issue_id == ^id, select: r.blocker_issue_id)))
  end

  test "a project with no cycles has no current or next one, nor one after its last", %{scope: scope, teammate: teammate} do
    key = "Chn#{System.unique_integer([:positive])}"

    {:ok, bare} =
      Projects.create_project(system_scope(), %{
        name: "No cycles",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        clone_path: "/tmp/#{key}"
      })

    Repo.delete_all(from(c in Cycle, where: c.project_id == ^bare.id))
    {:ok, issue} = Issues.create_issue(system_scope(), bare, %{title: "Unplanned"})
    scope = %{scope | user: %{teammate | admin: true}}

    assert {:error, {:invalid, :cycle, _message}} = Issues.change_issue(scope, issue, %{cycle: "current"})
    assert {:error, {:invalid, :cycle, _message}} = Issues.change_issue(scope, issue, %{cycle: "next"})

    %Cycle{project_id: bare.id}
    |> Cycle.changeset(%{starts_on: ~D[2026-11-10], ends_on: ~D[2026-11-23]})
    |> Repo.insert!()

    assert {:error, {:invalid, :cycle, _message}} = Issues.change_issue(scope, issue, %{cycle: "next"})
  end

  test "a ticket the person cannot open, or one read under the wrong project, is not found", %{
    issue: issue,
    project: other
  } do
    assert {:error, :not_found} = Issues.change_issue(user_scope(project_ids: []), issue, %{title: "Renamed"})

    assert {:error, :not_found} =
             Issues.change_issue(system_scope(), %{issue | project_id: other.id}, %{title: "Renamed"})

    assert {:error, :not_found} = Issues.change_issue(system_scope(), %{issue | id: "iss_missing"}, %{title: "Renamed"})
  end
end
