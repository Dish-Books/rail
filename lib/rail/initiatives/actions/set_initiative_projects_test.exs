defmodule Rail.Initiatives.Actions.SetInitiativeProjectsTest do
  use Rail.DataCase, async: true

  alias Rail.Initiatives
  alias Rail.Initiatives.Schemas.Initiative
  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Projects

  setup %{project: project} do
    key = "SIP#{System.unique_integer([:positive])}"

    {:ok, other} =
      Projects.create_project(system_scope(), %{
        name: "Joined",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        clone_path: "/tmp/#{key}"
      })

    {:ok, initiative} = Initiatives.create_initiative(system_scope(), [project], %{name: "Spans #{key}"})
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Ours"})
    {:ok, issue} = Issues.set_issue_initiative(system_scope(), issue, initiative.id)
    %{other: other, initiative: initiative, issue: issue}
  end

  test "adds a project, so its tickets can join, and tells both projects", %{
    project: %{id: project_id} = project,
    other: %{id: other_id} = other,
    initiative: %{id: initiative_id} = initiative
  } do
    Phoenix.PubSub.subscribe(Rail.PubSub, "initiatives")
    scope = user_scope(project_ids: [project_id, other_id])

    assert {:ok, %Initiative{projects: projects}} =
             Initiatives.set_initiative_projects(scope, initiative, [project, other])

    assert Enum.sort(Enum.map(projects, & &1.id)) == Enum.sort([project_id, other_id])
    assert_receive {:initiatives_changed, ^project_id}
    assert_receive {:initiatives_changed, ^other_id}

    {:ok, theirs} = Issues.create_issue(system_scope(), other, %{title: "Theirs"})
    assert {:ok, %Issue{initiative_id: ^initiative_id}} = Issues.set_issue_initiative(scope, theirs, initiative_id)
  end

  test "dropping a project takes its tickets out of the initiative and tells their pages", %{
    project: %{id: project_id} = project,
    other: %{id: other_id} = other,
    initiative: initiative,
    issue: %{id: issue_id}
  } do
    {:ok, initiative} = Initiatives.set_initiative_projects(system_scope(), initiative, [project, other])
    Phoenix.PubSub.subscribe(Rail.PubSub, "initiatives")
    Phoenix.PubSub.subscribe(Rail.PubSub, "issues")

    assert {:ok, %Initiative{projects: [%{id: ^other_id}]}} =
             Initiatives.set_initiative_projects(system_scope(), initiative, [other])

    assert_receive {:initiatives_changed, ^project_id}
    assert_receive {:issue_changed, ^issue_id}
    assert %Issue{initiative_id: nil} = Repo.get!(Issue, issue_id)
  end

  test "no projects is the changeset's error and changes nothing", %{
    initiative: %{id: initiative_id} = initiative,
    issue: %{id: issue_id}
  } do
    assert {:error, changeset} = Initiatives.set_initiative_projects(system_scope(), initiative, [])
    assert %{projects: ["must include at least one project"]} = errors_on(changeset)
    assert %Issue{initiative_id: ^initiative_id} = Repo.get!(Issue, issue_id)
  end

  test "a scope that cannot open every project, old or new, is refused; one that opens none finds nothing", %{
    project: project,
    other: other,
    initiative: initiative
  } do
    assert {:error, :not_authorized} =
             Initiatives.set_initiative_projects(user_scope(project_ids: [project.id]), initiative, [project, other])

    assert {:error, :not_found} =
             Initiatives.set_initiative_projects(user_scope(project_ids: [other.id]), initiative, [other])

    {:ok, initiative} = Initiatives.set_initiative_projects(system_scope(), initiative, [project, other])

    assert {:error, :not_authorized} =
             Initiatives.set_initiative_projects(user_scope(project_ids: [other.id]), initiative, [other])
  end
end
