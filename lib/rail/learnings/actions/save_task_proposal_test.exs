defmodule Rail.Learnings.Actions.SaveTaskProposalTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Learnings
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Learnings.Workers.EmbedLearning
  alias Rail.Pipeline.Schemas.DiffComment

  setup %{project: project} do
    %{task: learnings_task(project, "STP-1", :finalize)}
  end

  test "an add drafts a proposed rule, pends a proposal of the task's, queues its embedding and is heard", %{
    project: %{id: project_id},
    task: %{id: task_id} = task
  } do
    Phoenix.PubSub.subscribe(Rail.PubSub, "learnings")

    assert {:ok, %LearningProposal{action: :add, status: :pending, task_id: ^task_id, learning_id: draft_id}} =
             Learnings.save_task_proposal(task, %{
               action: "add",
               title: "Broadcast after commit",
               rule: "Broadcast after the write commits.",
               kind: "convention",
               roles: ["engineer"],
               path_glob: nil
             })

    assert %Learning{status: :proposed, project_id: ^project_id, roles: [:engineer]} = Repo.get!(Learning, draft_id)
    assert_enqueued(worker: EmbedLearning, args: %{learning_id: draft_id})
    assert_received {:learnings_changed, ^project_id}
  end

  test "a rewrite, a retire and a promote target an active rule, never a draft, a retired one or another project's", %{
    project: project,
    task: task
  } do
    %Learning{id: active_id} = learning(project, %{rule: "Send each comment", kind: :decision}, status: :active)
    %Learning{id: draft_id} = learning(project, %{rule: "Retry twice", kind: :qa}, status: :proposed)
    %Learning{id: retired_id} = learning(project, %{rule: "Old", kind: :qa}, status: :retired)
    %{project: elsewhere} = triage_project()
    %Learning{id: other_id} = learning(elsewhere, %{rule: "Theirs", kind: :qa}, status: :active)

    assert {:ok, %LearningProposal{action: :rewrite, target_ids: [^active_id]}} =
             Learnings.save_task_proposal(task, %{
               action: "rewrite",
               target: active_id,
               rule: "Send the round's comments as one message.",
               kind: "decision"
             })

    assert {:ok, %LearningProposal{action: :retire, learning_id: ^active_id, summary: "Gone since RAIL-112"}} =
             Learnings.save_task_proposal(task, %{action: "retire", target: active_id, summary: "Gone since RAIL-112"})

    assert {:ok, %LearningProposal{action: :promote, learning_id: ^active_id, promote_to: :credo_check}} =
             Learnings.save_task_proposal(task, %{action: "promote", target: active_id, promote_to: "credo_check"})

    for target <- [draft_id, retired_id, other_id, nil], action <- ["rewrite", "retire", "promote"] do
      assert {:error, :not_found} =
               Learnings.save_task_proposal(task, %{
                 action: action,
                 target: target,
                 rule: "New",
                 kind: "qa",
                 promote_to: "claude_md"
               })
    end
  end

  test "a promote names where the rule goes, and a rewrite must change the rule's wording", %{
    project: project,
    task: task
  } do
    %Learning{id: rule_id} = learning(project, %{rule: "Assign the grid in mount.", kind: :convention})

    for promote_to <- [nil, "wiki"] do
      assert {:error, :bad_action} =
               Learnings.save_task_proposal(task, %{action: "promote", target: rule_id, promote_to: promote_to})
    end

    assert {:error, :unchanged} =
             Learnings.save_task_proposal(task, %{
               action: "rewrite",
               target: rule_id,
               rule: " Assign the grid in mount. ",
               why: "Missed twice, so make it a Credo check.",
               kind: "convention"
             })
  end

  test "a rule already being promoted, by a pending proposal or an unfinished issue, is not promoted again", %{
    project: project,
    task: task
  } do
    %Learning{id: pending_id} = learning(project, %{rule: "Assign the grid in mount.", kind: :convention})
    %Learning{id: filed_id} = learning(project, %{rule: "Take Rail.Scope first.", kind: :convention})
    %Learning{id: canceled_id} = learning(project, %{rule: "Broadcast after commit.", kind: :convention})

    %LearningProposal{id: pending_proposal} =
      Repo.insert!(%LearningProposal{
        project_id: project.id,
        action: :promote,
        learning_id: pending_id,
        promote_to: :credo_check
      })

    {:ok, %{identifier: identifier} = open} =
      Rail.Issues.create_issue(system_scope(), project, %{title: "A Credo check", description: "", origin: :curator})

    {:ok, canceled} =
      Rail.Issues.create_issue(system_scope(), project, %{title: "A role prompt", description: "", origin: :curator})

    canceled |> Ecto.Changeset.change(state: :canceled) |> Repo.update!()

    for {id, issue} <- [{filed_id, open}, {canceled_id, canceled}] do
      Repo.insert!(%LearningProposal{
        project_id: project.id,
        action: :promote,
        learning_id: id,
        promote_to: :role_prompt,
        status: :approved,
        issue_id: issue.id
      })
    end

    assert {:error, {:promotion_underway, %LearningProposal{id: ^pending_proposal}}} =
             Learnings.save_task_proposal(task, %{action: "promote", target: pending_id, promote_to: "role_prompt"})

    assert {:error, {:promotion_underway, %LearningProposal{issue: %{identifier: ^identifier}}}} =
             Learnings.save_task_proposal(task, %{action: "promote", target: filed_id, promote_to: "claude_md"})

    assert {:ok, %LearningProposal{action: :promote, learning_id: ^canceled_id}} =
             Learnings.save_task_proposal(task, %{action: "promote", target: canceled_id, promote_to: "claude_md"})

    assert {:ok, %LearningProposal{action: :retire}} =
             Learnings.save_task_proposal(task, %{action: "retire", target: filed_id})
  end

  test "an add cites only its own task's sightings, which become the rule's once approved", %{
    project: project,
    task: task
  } do
    {:ok, [%{id: mine_id}, %{id: also_id}]} =
      Learnings.record_corrections(task, [
        %DiffComment{id: "dcm_stp_1", path: "a.ex", line_text: "x", body: "Use the factory"},
        %DiffComment{id: "dcm_stp_2", path: "b.ex", line_text: "y", body: "Here too"}
      ])

    {:ok, [%{id: theirs_id}]} =
      Learnings.record_corrections(learnings_task(project, "STP-2"), [
        %DiffComment{id: "dcm_stp_3", path: "c.ex", line_text: "z", body: "Not this task's"}
      ])

    assert {:ok, %LearningProposal{id: id, evidence_ids: [^mine_id]}} =
             Learnings.save_task_proposal(task, %{
               action: "add",
               rule: "Build rows with the factory.",
               kind: "convention",
               evidence: [mine_id, theirs_id, "obs_none"]
             })

    assert {:ok, %LearningProposal{evidence_ids: [^mine_id, ^also_id]} = proposal} =
             Learnings.save_task_proposal(task, %{proposal: id, evidence: [mine_id, also_id], title: "Factories"})

    assert {:ok, _approved} = Learnings.approve_learning_proposal(system_scope(), proposal)

    assert [%{id: ^mine_id}, %{id: ^also_id}] =
             Repo.all(
               from o in Rail.Learnings.Schemas.Observation,
                 where: o.learning_id == ^proposal.learning_id,
                 order_by: o.source_id
             )
  end

  test "an approved rewrite activates the new wording and retires the vague one", %{
    project: project,
    task: task
  } do
    vague = learning(project, %{rule: "Be careful with comments", kind: :decision})

    {:ok, proposal} =
      Learnings.save_task_proposal(task, %{
        action: "rewrite",
        target: vague.id,
        rule: "Send a review round's comments as one message.",
        kind: "decision"
      })

    assert {:ok, _approved} = Learnings.approve_learning_proposal(system_scope(), proposal)
    assert %Learning{status: :active} = Repo.get!(Learning, proposal.learning_id)
    assert %Learning{status: :retired} = Repo.reload!(vague)
  end

  test "a revise naming only the title keeps the action, the target and the draft's roles and path glob", %{
    project: project,
    task: task
  } do
    %Learning{id: active_id} = learning(project, %{rule: "Send each comment", kind: :decision}, status: :active)

    {:ok, %LearningProposal{id: id, learning_id: draft_id}} =
      Learnings.save_task_proposal(task, %{
        action: "rewrite",
        target: active_id,
        title: "One round",
        rule: "Send the round as one message.",
        kind: "decision",
        roles: ["engineer", "review"],
        path_glob: "lib/rail/pipeline/**"
      })

    assert {:ok, %LearningProposal{id: ^id, action: :rewrite, target_ids: [^active_id], title: "Narrower"}} =
             Learnings.save_task_proposal(task, %{proposal: id, title: "Narrower", roles: [], rule: nil})

    assert %Learning{roles: [:engineer, :review], path_glob: "lib/rail/pipeline/**"} = Repo.get!(Learning, draft_id)

    assert {:ok, %LearningProposal{}} = Learnings.save_task_proposal(task, %{proposal: id, path_glob: "lib/rail/**"})
    assert %Learning{rule: "Send the round as one message.", path_glob: "lib/rail/**"} = Repo.get!(Learning, draft_id)
  end

  test "a retire's revise changes only its title and summary", %{project: project, task: task} do
    %Learning{id: active_id} = learning(project, %{rule: "Run assets.build", kind: :environment}, status: :active)
    {:ok, %LearningProposal{id: id}} = Learnings.save_task_proposal(task, %{action: "retire", target: active_id})

    assert {:ok, %LearningProposal{learning_id: ^active_id, summary: "Setup builds them now"}} =
             Learnings.save_task_proposal(task, %{proposal: id, summary: "Setup builds them now", rule: "Ignored"})

    assert %Learning{rule: "Run assets.build", status: :active} = Repo.get!(Learning, active_id)
  end

  test "a revise clears the Approve or Reject chosen for what the proposal said before", %{task: task} do
    {:ok, proposal} = Learnings.save_task_proposal(task, %{action: "add", rule: "Lock the row", kind: "convention"})
    {:ok, _chosen} = Learnings.choose_task_proposal(system_scope(), proposal, :approved)

    assert {:ok, %LearningProposal{status: :pending, choice: nil, decided_at: nil}} =
             Learnings.save_task_proposal(task, %{proposal: proposal.id, rule: "Lock the row first"})
  end

  test "a decided proposal, another task's and an unknown one cannot be revised", %{project: project, task: task} do
    {:ok, decided} = Learnings.save_task_proposal(task, %{action: "add", rule: "Lock the row", kind: "convention"})
    {:ok, _rejected} = Learnings.reject_learning_proposal(system_scope(), decided)
    other_task = learnings_task(project, "STP-2", :finalize)
    {:ok, theirs} = Learnings.save_task_proposal(other_task, %{action: "add", rule: "Theirs", kind: "qa"})

    assert {:error, :already_decided} = Learnings.save_task_proposal(task, %{proposal: decided.id, title: "Again"})
    assert {:error, :not_found} = Learnings.save_task_proposal(task, %{proposal: theirs.id, title: "Mine now"})
    assert {:error, :not_found} = Learnings.save_task_proposal(task, %{proposal: "lpr_gone", title: "Nothing"})
    assert {:ok, %LearningProposal{status: :rejected, title: nil}} = Learnings.get_learning_proposal(decided.id)
  end

  test "a bad draft comes back as its changeset and leaves nothing behind, and an unknown action is refused", %{
    project: project,
    task: task
  } do
    assert {:error, %Ecto.Changeset{}} = Learnings.save_task_proposal(task, %{action: "add", kind: "convention"})
    {:ok, %LearningProposal{id: id}} = Learnings.save_task_proposal(task, %{action: "add", rule: "Ok", kind: "qa"})

    assert {:error, %Ecto.Changeset{}} =
             Learnings.save_task_proposal(task, %{proposal: id, kind: "nonsense", title: "Kept back"})

    assert {:error, :bad_action} = Learnings.save_task_proposal(task, %{action: "merge", rule: "Two", kind: "qa"})
    assert [%LearningProposal{id: ^id, title: nil}] = Learnings.list_learning_proposals(task_id: task.id)
    assert {:ok, [%Learning{rule: "Ok"}]} = Learnings.list_learnings(project_id: project.id, status: :proposed)
  end
end
