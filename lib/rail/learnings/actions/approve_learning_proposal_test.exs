defmodule Rail.Learnings.Actions.ApproveLearningProposalTest do
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Learnings
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Pipeline.Schemas.DiffComment
  alias Rail.Users

  setup %{project: project} do
    id = System.unique_integer([:positive])

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "alp-1-#{id}",
        login: "dana-#{id}",
        name: "Dana",
        email: "dana-#{id}@alp.example"
      })

    %{scope: Rail.Scope.for_user(user), user_id: user.id, project_id: project.id}
  end

  test "an add activates its draft with the person as approver", %{
    project: %{id: project_id} = project,
    scope: scope,
    user_id: user_id
  } do
    draft = learning(project, %{rule: "Draft", kind: :convention}, status: :proposed)
    proposal = Repo.insert!(%LearningProposal{project_id: project.id, action: :add, learning_id: draft.id})
    Phoenix.PubSub.subscribe(Rail.PubSub, "learnings")

    assert {:ok, %LearningProposal{status: :approved, decided_by_id: ^user_id}} =
             Learnings.approve_learning_proposal(scope, proposal)

    assert %Learning{status: :active, auto: false, approved_by_id: ^user_id} = Repo.reload!(draft)
    assert_received {:learnings_changed, ^project_id}
  end

  test "a task's approved proposal leaves the queue and stays on the task's list with who approved it", %{
    project: project,
    scope: scope,
    user_id: user_id
  } do
    task = learnings_task(project, "ALP-1", :finalize)
    {:ok, %{id: id} = proposal} = Learnings.save_task_proposal(task, %{action: "add", rule: "Lock it", kind: "qa"})

    assert {:ok, %LearningProposal{status: :approved}} = Learnings.approve_learning_proposal(scope, proposal)
    assert {:error, :already_decided} = Learnings.approve_learning_proposal(scope, proposal)
    refute Enum.any?(Learnings.list_learning_proposals(project_id: project.id), &(&1.id == id))

    assert [%LearningProposal{id: ^id, decided_by: %{id: ^user_id}, learning: %Learning{status: :active}}] =
             Learnings.list_learning_proposals(task_id: task.id, statuses: [:pending, :approved, :rejected])
  end

  test "an approved add makes the sightings it cites its rule's, leaving one already another rule's", %{
    project: project,
    scope: scope
  } do
    %{id: draft_id} = draft = learning(project, %{rule: "Name the factory", kind: :convention}, status: :proposed)
    %{id: other_id} = learning(project, %{rule: "Other", kind: :convention})
    task = learnings_task(project, "PRP-0")

    {:ok, [cited, claimed]} =
      Learnings.record_corrections(task, [
        %DiffComment{id: "dcm_prp_0", path: "a.ex", line_text: "x", body: "Use the factory"},
        %Rail.Pipeline.Schemas.Finding{id: "fnd_prp_0", kind: :code, title: "No factory", rule_id: other_id}
      ])

    proposal =
      Repo.insert!(%LearningProposal{
        project_id: project.id,
        action: :add,
        learning_id: draft.id,
        evidence_ids: [cited.id, claimed.id]
      })

    assert {:ok, _approved} = Learnings.approve_learning_proposal(scope, proposal)
    assert %Learning{status: :active} = Repo.reload!(draft)
    assert %{learning_id: ^draft_id} = Repo.reload!(cited)
    assert %{learning_id: ^other_id} = Repo.reload!(claimed)
  end

  test "a merge and a rewrite activate the draft and retire their targets", %{project: project, scope: scope} do
    for action <- [:merge, :rewrite] do
      targets = for n <- 1..2, do: learning(project, %{rule: "Old #{action} #{n}", kind: :convention})
      draft = learning(project, %{rule: "New #{action}", kind: :convention}, status: :proposed)

      proposal =
        Repo.insert!(%LearningProposal{
          project_id: project.id,
          action: action,
          learning_id: draft.id,
          target_ids: Enum.map(targets, & &1.id)
        })

      assert {:ok, _approved} = Learnings.approve_learning_proposal(scope, proposal)
      assert %Learning{status: :active} = Repo.reload!(draft)
      assert Enum.all?(targets, &match?(%Learning{status: :retired, retired_at: %DateTime{}}, Repo.reload!(&1)))
    end
  end

  test "a retire retires its rule and rejects what else was pending on it", %{project: project, scope: scope} do
    rule = learning(project, %{rule: "Code gone", kind: :environment})
    override = Repo.insert!(%LearningProposal{project_id: project.id, action: :override, learning_id: rule.id})
    proposal = Repo.insert!(%LearningProposal{project_id: project.id, action: :retire, learning_id: rule.id})

    assert {:ok, _approved} = Learnings.approve_learning_proposal(scope, proposal)
    assert %Learning{status: :retired} = Repo.reload!(rule)
    assert %LearningProposal{status: :rejected} = Repo.reload!(override)
  end

  test "an add on a rule retired since is refused and the rule stays retired", %{project: project, scope: scope} do
    rule = learning(project, %{rule: "Retired since", kind: :convention}, status: :retired)
    proposal = Repo.insert!(%LearningProposal{project_id: project.id, action: :add, learning_id: rule.id})

    assert {:error, :retired} = Learnings.approve_learning_proposal(scope, proposal)
    assert %Learning{status: :retired} = Repo.reload!(rule)
    assert %LearningProposal{status: :pending} = Repo.reload!(proposal)
  end

  test "a conflict and an override are marked resolved and change no rule", %{project: project, scope: scope} do
    rule = learning(project, %{rule: "Order by severity", kind: :decision})

    for action <- [:conflict, :override] do
      proposal = Repo.insert!(%LearningProposal{project_id: project.id, action: action, learning_id: rule.id})
      assert {:ok, %LearningProposal{status: :approved}} = Learnings.approve_learning_proposal(scope, proposal)
    end

    assert %Learning{status: :active} = Repo.reload!(rule)
  end

  test "a promote opens a curator's issue naming no person, and keeps the rule active", %{project: project, scope: scope} do
    rule = learning(project, %{rule: "Context functions take Rail.Scope first", kind: :convention})

    proposal =
      Repo.insert!(%LearningProposal{
        project_id: project.id,
        action: :promote,
        learning_id: rule.id,
        promote_to: :credo_check,
        summary: "Broken 3 times"
      })

    assert {:ok, %LearningProposal{issue_id: issue_id}} = Learnings.approve_learning_proposal(scope, proposal)

    assert %Issue{
             title: "Move into a lint check: Context functions take Rail.Scope first",
             description: description,
             origin: :curator,
             created_by_user_id: nil
           } = Repo.get!(Issue, issue_id)

    assert description =~ "Context functions take Rail.Scope first"
    assert %Learning{status: :active} = Repo.reload!(rule)
  end

  test "a promote's issue is titled with the change the curator named", %{project: project, scope: scope} do
    rule = learning(project, %{rule: "LiveViews never call Repo", kind: :convention})

    proposal =
      Repo.insert!(%LearningProposal{
        project_id: project.id,
        action: :promote,
        learning_id: rule.id,
        promote_to: :credo_check,
        title: "A Credo check refuses Repo calls in a LiveView"
      })

    assert {:ok, %LearningProposal{issue_id: issue_id}} = Learnings.approve_learning_proposal(scope, proposal)
    assert %Issue{title: "A Credo check refuses Repo calls in a LiveView"} = Repo.get!(Issue, issue_id)
  end

  test "a promote whose issue cannot be opened is not approved", %{project: project, scope: scope} do
    rule = learning(project, %{rule: "Broken rule", kind: :convention})
    proposal = Repo.insert!(%LearningProposal{project_id: project.id, action: :promote, learning_id: rule.id})
    invalid = Ecto.Changeset.add_error(Ecto.Changeset.change(%Issue{}), :title, "can't be blank")

    expect(Rail.Issues, :create_issue, fn _scope, _project, _attrs -> {:error, invalid} end)

    assert {:error, ^invalid} = Learnings.approve_learning_proposal(scope, proposal)
    assert %LearningProposal{status: :pending} = Repo.reload!(proposal)
  end

  test "a second approval, from another click or tab, is told it was already decided", %{project: project, scope: scope} do
    draft = learning(project, %{rule: "Draft", kind: :convention}, status: :proposed)
    proposal = Repo.insert!(%LearningProposal{project_id: project.id, action: :add, learning_id: draft.id})

    assert {:ok, _approved} = Learnings.approve_learning_proposal(scope, proposal)
    assert {:error, :already_decided} = Learnings.approve_learning_proposal(scope, proposal)
  end

  test "pending proposals are listed oldest first, filtered by kind, and loaded whole", %{
    project: project,
    project_id: project_id
  } do
    old_rule = learning(project, %{rule: "Old", kind: :convention}, status: :proposed)
    %{id: target_id} = target = learning(project, %{rule: "Target", kind: :convention})
    draft = learning(project, %{rule: "Draft", kind: :decision}, status: :proposed)

    %{id: first_id} =
      Repo.insert!(%LearningProposal{project_id: project_id, action: :add, learning_id: old_rule.id})

    task = learnings_task(project, "PRP-1")

    {:ok, [observation]} =
      Learnings.record_corrections(task, [
        %DiffComment{id: "dcm_prp", path: "a.ex", line_text: "x", body: "Why"}
      ])

    %{id: second_id} =
      Repo.insert!(%LearningProposal{
        project_id: project_id,
        action: :merge,
        learning_id: draft.id,
        target_ids: [target.id],
        evidence_ids: [observation.id]
      })

    assert [%LearningProposal{id: ^first_id}, %LearningProposal{id: ^second_id, learning: %Learning{}}] =
             Learnings.list_learning_proposals(project_id: project_id)

    assert [%LearningProposal{id: ^second_id}] =
             Learnings.list_learning_proposals(project_id: project_id, kind: :decision)

    assert [%LearningProposal{id: ^first_id}, %LearningProposal{id: ^second_id}] =
             Learnings.list_learning_proposals(project_id: [project_id])

    assert [] = Learnings.list_learning_proposals(project_id: [])
    assert [_first, _second] = Enum.filter(Learnings.list_learning_proposals(), &(&1.project_id == project_id))

    assert {:ok,
            %LearningProposal{
              learning: %Learning{rule: "Draft"},
              targets: [%Learning{id: ^target_id}],
              evidence: [%{task: %{issue: %{identifier: "PRP-1"}}}]
            }} =
             Learnings.get_learning_proposal(second_id)

    assert {:error, :not_found} = Learnings.get_learning_proposal("lpr_none")
  end

  test "a search ranks pending proposals nearest their rule first, leaving out a rule not embedded yet", %{
    project: project,
    project_id: project_id
  } do
    near = learning(project, %{rule: "Near", kind: :convention}, embedding: [0.9, 0.1])
    far_rule = learning(project, %{rule: "Far", kind: :convention}, embedding: [0.1, 0.9])
    unembedded = learning(project, %{rule: "Unembedded", kind: :convention})

    %{id: far_id} = Repo.insert!(%LearningProposal{project_id: project_id, action: :retire, learning_id: far_rule.id})
    %{id: near_id} = Repo.insert!(%LearningProposal{project_id: project_id, action: :retire, learning_id: near.id})
    Repo.insert!(%LearningProposal{project_id: project_id, action: :retire, learning_id: unembedded.id})

    assert [%LearningProposal{id: ^near_id}, %LearningProposal{id: ^far_id}] =
             Learnings.list_learning_proposals(project_id: project_id, embedding: vector([1.0]))
  end
end
