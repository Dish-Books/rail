defmodule Rail.Learnings.Actions.CurateLearningsTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Git
  alias Rail.GitHub.Client
  alias Rail.Learnings
  alias Rail.Learnings.Schemas.CuratorPass
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Learnings.Schemas.Observation
  alias Rail.Learnings.Workers.CollectPullRequest
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Support
  alias Rail.Support.Schemas.ChatMessage
  alias Rail.Tools

  setup do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)

    %{project: project} = triage_project()

    {:ok, _curator} =
      Roles.create_role(system_scope(), project, %{
        stage: :curator,
        name: "Curator",
        model: "claude-opus-5-5",
        system_prompt: "You curate.",
        cli: :claude
      })

    Req.Test.stub(Client, fn conn ->
      case conn.request_path do
        "/app/installations/" <> _rest ->
          Req.Test.json(conn, %{"token" => "ghs_token"})

        "/repos/" <> _pulls ->
          Req.Test.json(conn, [
            %{
              "number" => 31,
              "merged_at" => DateTime.to_iso8601(DateTime.utc_now()),
              "updated_at" => DateTime.to_iso8601(DateTime.utc_now())
            }
          ])
      end
    end)

    tasks = for n <- 1..4, do: learnings_task(project, "CUR-#{n}")

    sighting = fn task, attrs ->
      Repo.insert!(
        Map.merge(
          %Observation{project_id: project.id, task_id: task.id, source_kind: :extraction, text: "Use the factory"},
          attrs
        )
      )
    end

    %{project: project, tasks: tasks, sighting: sighting}
  end

  test "proposals are inserted, those naming another project's ids are dropped, and what was read is stamped", %{
    project: project,
    tasks: [one, two | _rest],
    sighting: sighting
  } do
    %{id: first_id} = first = sighting.(one, %{})
    second = sighting.(two, %{text: "Rows through the factory"})
    retiring = learning(project, %{rule: "Use SyncIssues", kind: :environment})
    targets = for n <- 1..2, do: learning(project, %{rule: "Factory #{n}", kind: :convention})
    test = self()

    expect(Tools, :run_agent, fn _role, argv, opts ->
      assert Enum.any?(argv, &(&1 =~ Learning.writing_guide()))
      assert Enum.any?(argv, &(&1 =~ "You never add a rule"))
      assert Enum.any?(argv, &(&1 =~ "/workspace is a checkout of the default branch"))
      refute Keyword.has_key?(opts, :read_only_mounts)

      send(
        test,
        {:read, File.read!(Path.join(opts[:cd], "observations.md")), File.read!(Path.join(opts[:cd], "rules.md"))}
      )

      File.write!(
        Path.join(opts[:cd], "result.json"),
        Jason.encode!(%{
          "outcomes" => [%{"observation" => second.id, "outcome" => "dismiss"}],
          "proposals" => [
            %{
              "action" => "merge",
              "title" => "Use the factory",
              "targets" => Enum.map(targets, & &1.id),
              "rule" => "Tests build rows with the factory",
              "kind" => "convention",
              "roles" => ["engineer", "nonsense"],
              "evidence" => [first.id]
            },
            %{"action" => "add", "rule" => "A new rule", "kind" => "convention", "evidence" => [first.id]},
            %{"action" => "retire", "learning" => retiring.id, "summary" => "Code gone in #109"},
            %{"action" => "retire", "learning" => "lrn_foreign"},
            %{"action" => "retire"},
            %{"action" => "merge", "targets" => ["lrn_foreign"], "rule" => "x", "kind" => "convention"},
            %{
              "action" => "rewrite",
              "targets" => [retiring.id],
              "evidence" => ["obs_not_read"],
              "rule" => "y",
              "kind" => "convention"
            },
            %{"action" => "nonsense"},
            "not a proposal"
          ]
        })
      )

      {:ok, ""}
    end)

    assert {:ok, %CuratorPass{id: pass_id, finished_at: %DateTime{}, error: nil}} = Learnings.curate_learnings(project)

    assert_received {:read, observations, rules}
    assert observations =~ first.id
    assert rules =~ retiring.id

    assert [
             %LearningProposal{
               action: :merge,
               curator_pass_id: ^pass_id,
               evidence_ids: [^first_id],
               learning: %Learning{status: :proposed, roles: [:engineer]}
             },
             %LearningProposal{action: :retire, summary: "Code gone in #109"}
           ] =
             Repo.all(
               from p in LearningProposal, where: p.project_id == ^project.id, order_by: p.action, preload: :learning
             )

    refute Repo.get_by(Learning, rule: "A new rule")
    assert %Observation{curator_pass_id: ^pass_id, learning_id: nil} = Repo.reload!(first)
    assert %Observation{curator_pass_id: ^pass_id, learning_id: nil} = Repo.reload!(second)
    assert_enqueued(worker: CollectPullRequest, args: %{project_id: project.id, number: 31})

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      refute File.read!(Path.join(opts[:cd], "observations.md")) =~ first.id
      File.write!(Path.join(opts[:cd], "result.json"), ~s({"outcomes": [], "proposals": []}))
      {:ok, ""}
    end)

    assert {:ok, %CuratorPass{}} = Learnings.curate_learnings(project)
  end

  test "a failed pass stamps nothing, so the next pass reads it", %{
    project: project,
    tasks: [one | _rest],
    sighting: sighting
  } do
    observation = sighting.(one, %{})
    expect(Tools, :run_agent, fn _role, _argv, _opts -> {:error, {:exit, 2, "broke\n"}} end)

    assert {:error, {{:exit, 2, "broke"}, %CuratorPass{finished_at: nil, error: "Curator exited with code 2: broke"}}} =
             Learnings.curate_learnings(project)

    assert %Observation{curator_pass_id: nil} = Repo.reload!(observation)

    expired =
      ~s({"type":"result","is_error":true,"error":"authentication_failed","result":"OAuth session expired"}\n)

    expect(Tools, :run_agent, fn _role, _argv, _opts -> {:error, {:exit, 1, expired}} end)

    error =
      "Curator exited with code 1: OAuth session expired. Sign the backend in again under Settings → Backends."

    assert {:error, {{:exit, 1, _reason}, %CuratorPass{error: ^error}}} = Learnings.curate_learnings(project)
  end

  test "the curator adds nothing and changes no rule on its own: an add backed by three tasks is dropped, a retire waits",
       %{project: project, tasks: [one, two, three | _rest], sighting: sighting} do
    backed = Enum.map([one, two, three], &sighting.(&1, %{}))
    active = learning(project, %{rule: "House rule", kind: :convention})

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      proposals = [
        %{"action" => "add", "rule" => "Three tasks", "kind" => "convention", "evidence" => Enum.map(backed, & &1.id)},
        %{"action" => "retire", "learning" => active.id, "summary" => "code gone"}
      ]

      File.write!(Path.join(opts[:cd], "result.json"), Jason.encode!(%{"proposals" => proposals}))
      {:ok, ""}
    end)

    {:ok, _pass} = Learnings.curate_learnings(project)

    refute Repo.get_by(Learning, rule: "Three tasks")
    assert %Learning{status: :active} = Repo.reload!(active)
    assert [%LearningProposal{action: :retire, status: :pending}] = Repo.all(LearningProposal)
  end

  test "a sighting links only to an active rule, never to a draft or a retired one", %{
    project: project,
    tasks: [one, two, three | _rest],
    sighting: sighting
  } do
    %{id: active_id} = learning(project, %{rule: "Active", kind: :convention})
    draft = learning(project, %{rule: "Draft", kind: :convention}, status: :proposed)
    retired = learning(project, %{rule: "Retired", kind: :convention}, status: :retired)
    [seen, drafted, gone] = Enum.map([one, two, three], &sighting.(&1, %{}))

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      outcomes = [
        %{"observation" => seen.id, "outcome" => "link", "learning" => active_id},
        %{"observation" => drafted.id, "outcome" => "link", "learning" => draft.id},
        %{"observation" => gone.id, "outcome" => "link", "learning" => retired.id}
      ]

      File.write!(Path.join(opts[:cd], "result.json"), Jason.encode!(%{"outcomes" => outcomes}))
      {:ok, ""}
    end)

    {:ok, _pass} = Learnings.curate_learnings(project)

    assert %Observation{learning_id: ^active_id} = Repo.reload!(seen)
    assert %Observation{learning_id: nil} = Repo.reload!(drafted)
    assert %Observation{learning_id: nil} = Repo.reload!(gone)
  end

  test "a support rule waits on its chat: proposals.md leaves it out, and sightings leave it pending", %{
    project: project,
    tasks: [one, two, three | _rest],
    sighting: sighting
  } do
    app_id = "app_#{System.unique_integer([:positive])}"

    Req.Test.stub(Rail.Intercom, fn
      %{request_path: "/me"} = conn ->
        Req.Test.json(conn, %{"app" => %{"id_code" => app_id}})

      %{request_path: "/conversations/91"} = conn ->
        Req.Test.json(conn, %{
          "id" => "91",
          "updated_at" => 1_790_000_100,
          "created_at" => 1_790_000_000,
          "state" => "open",
          "source" => %{"id" => "s91", "author" => %{"type" => "user", "name" => "Maya"}, "body" => "<p>Export?</p>"}
        })
    end)

    {:ok, workspace} =
      Support.create_intercom_workspace(system_scope(), project, %{
        "name" => "Acme Support",
        "access_token" => "tok",
        "client_id" => "cid",
        "client_secret" => "secret"
      })

    {:ok, conversation} = Support.sync_intercom_conversation(workspace, "91")
    line = Repo.insert!(%ChatMessage{conversation_id: conversation.id, author: :agent, text: "Proposed it."})
    rule = %{"key" => "print", "title" => "No printing", "rule" => "Use the factory", "kind" => "convention"}

    {:ok, %{added: [%LearningProposal{id: proposal_id, learning_id: draft_id}]}} =
      Learnings.save_support_proposals(conversation, line, [rule])

    sightings = Enum.map([one, two, three], &sighting.(&1, %{}))

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      refute File.read!(Path.join(opts[:cd], "proposals.md")) =~ draft_id

      File.write!(
        Path.join(opts[:cd], "result.json"),
        Jason.encode!(%{
          "outcomes" => Enum.map(sightings, &%{"observation" => &1.id, "outcome" => "link", "learning" => draft_id})
        })
      )

      {:ok, ""}
    end)

    {:ok, _pass} = Learnings.curate_learnings(project)

    assert %Learning{status: :proposed} = Repo.get!(Learning, draft_id)
    assert %LearningProposal{status: :pending, evidence_ids: []} = Repo.get!(LearningProposal, proposal_id)
  end

  test "rules are linked to, and conflicts and promotions are proposed between active rules", %{
    project: project,
    tasks: [one | _rest],
    sighting: sighting
  } do
    draft = learning(project, %{rule: "Draft", kind: :convention}, status: :proposed)
    %{id: active_id} = active = learning(project, %{rule: "Active", kind: :decision})
    other = learning(project, %{rule: "Other", kind: :decision})
    seen = sighting.(one, %{})

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      File.write!(
        Path.join(opts[:cd], "result.json"),
        Jason.encode!(%{
          "outcomes" => [
            %{"observation" => seen.id, "outcome" => "link", "learning" => active.id},
            %{"observation" => "obs_unread", "outcome" => "link", "learning" => active.id}
          ],
          "proposals" => [
            %{"action" => "add", "learning" => active.id},
            %{"action" => "conflict", "learning" => active.id, "targets" => [other.id], "summary" => "they disagree"},
            %{"action" => "conflict", "learning" => active.id, "targets" => [draft.id]},
            %{"action" => "conflict", "learning" => active.id},
            %{"action" => "retire", "learning" => draft.id},
            %{"action" => "promote", "learning" => active.id, "promote_to" => "credo_check"},
            %{"action" => "rewrite", "rule" => "No targets", "kind" => "convention"},
            %{"action" => "rewrite", "targets" => [active.id], "rule" => "", "kind" => "convention"}
          ]
        })
      )

      {:ok, ""}
    end)

    {:ok, _pass} = Learnings.curate_learnings(project)

    assert %Observation{learning_id: ^active_id} = Repo.reload!(seen)

    assert [:conflict, :promote] =
             Repo.all(
               from p in LearningProposal, where: p.project_id == ^project.id, order_by: p.action, select: p.action
             )

    assert %LearningProposal{promote_to: :credo_check} =
             Repo.get_by!(LearningProposal, action: :promote, learning_id: active_id)
  end

  test "a pass posts nothing to Slack, even with an alerts channel picked, and broadcasts what it changed", %{
    project: %{id: project_id} = project,
    tasks: [one | _rest],
    sighting: sighting
  } do
    %{workspace: workspace, channel: channel} = connect_slack_channel(project)

    {:ok, _project} =
      Projects.update_project(system_scope(), project, %{
        "learnings_slack_workspace_id" => workspace.id,
        "learnings_channel_external_id" => channel.external_id
      })

    Phoenix.PubSub.subscribe(Rail.PubSub, "learnings")
    Req.Test.stub(Rail.Slack, fn _conn -> flunk("posted to Slack") end)

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      File.write!(Path.join(opts[:cd], "result.json"), ~s({"outcomes": [], "proposals": []}))
      {:ok, ""}
    end)

    assert {:ok, %CuratorPass{}} = Learnings.curate_learnings(project)

    seen = sighting.(one, %{})
    stale = learning(project, %{rule: "Stale", kind: :convention})

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      File.write!(
        Path.join(opts[:cd], "result.json"),
        Jason.encode!(%{"proposals" => [%{"action" => "retire", "learning" => stale.id, "evidence" => [seen.id]}]})
      )

      {:ok, ""}
    end)

    assert {:ok, %CuratorPass{id: pass_id}} = Learnings.curate_learnings(project)
    assert_received {:learnings_changed, ^project_id}
    assert [%LearningProposal{action: :retire, curator_pass_id: ^pass_id}] = Repo.all(LearningProposal)
  end

  test "a pass names a design comment's sighting as a design comment", %{
    project: project,
    tasks: [one | _rest]
  } do
    {:ok, [_sighting]} =
      Learnings.record_corrections(one, [
        %PlanComment{
          id: "pcm_cur",
          target: :design,
          option_key: "lanes",
          selector: "#needs",
          element_text: "Needs you",
          element_tag: "h2",
          body: "Say how long it waited",
          capture: %Rail.Pipeline.Schemas.PlanCommentCapture{html: "<h2>Needs you</h2>", width: 90, height: 20}
        }
      ])

    test = self()

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      send(test, {:read, File.read!(Path.join(opts[:cd], "observations.md"))})
      File.write!(Path.join(opts[:cd], "result.json"), ~s({"outcomes": [], "proposals": []}))
      {:ok, ""}
    end)

    assert {:ok, %CuratorPass{}} = Learnings.curate_learnings(project)
    assert_received {:read, observations}
    assert observations =~ "Design comment"
  end

  test "a pass names a ticket comment's sighting as a ticket comment", %{
    project: project,
    tasks: [one | _rest]
  } do
    {:ok, [_sighting]} =
      Learnings.record_corrections(one, [
        %PlanComment{
          id: "pcm_cur_ticket",
          target: :ticket,
          element_kind: :priority,
          element_label: "Priority",
          element_occurrence: 1,
          element_text: "Medium",
          body: "Blocks the release notes, so High."
        }
      ])

    test = self()

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      send(test, {:read, File.read!(Path.join(opts[:cd], "observations.md"))})
      File.write!(Path.join(opts[:cd], "result.json"), ~s({"outcomes": [], "proposals": []}))
      {:ok, ""}
    end)

    assert {:ok, %CuratorPass{}} = Learnings.curate_learnings(project)
    assert_received {:read, observations}
    assert observations =~ "Ticket comment"
  end

  test "the pass's folder is gone after it, whether it finished or failed", %{project: project} do
    test = self()

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      send(test, {:dir, opts[:cd]})
      File.write!(Path.join(opts[:cd], "result.json"), ~s({}))
      {:ok, ""}
    end)

    assert {:ok, _pass} = Learnings.curate_learnings(project)
    assert_received {:dir, dir}
    refute File.exists?(dir)

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      send(test, {:dir, opts[:cd]})
      {:error, {:exit, 1, ""}}
    end)

    assert {:error, _failed} = Learnings.curate_learnings(project)
    assert_received {:dir, failed_dir}
    refute File.exists?(failed_dir)
  end

  test "a proposal the same as one still pending is dropped, from a later pass or the same one", %{project: project} do
    [one, two, three] = for n <- 1..3, do: learning(project, %{rule: "Rule #{n}", kind: :convention})

    same = [
      %{"action" => "retire", "learning" => one.id},
      %{"action" => "promote", "learning" => one.id, "promote_to" => "credo_check"},
      %{"action" => "conflict", "learning" => two.id, "targets" => [three.id]},
      %{"action" => "merge", "targets" => [two.id, three.id], "rule" => "Merged", "kind" => "convention"},
      %{"action" => "merge", "targets" => [three.id, two.id], "rule" => "Merged again", "kind" => "convention"}
    ]

    different = [
      %{"action" => "retire", "learning" => two.id},
      %{"action" => "conflict", "learning" => two.id, "targets" => [one.id]},
      %{"action" => "rewrite", "targets" => [two.id, three.id], "rule" => "Rewritten", "kind" => "convention"}
    ]

    for proposals <- [same, same ++ different] do
      expect(Tools, :run_agent, fn _role, _argv, opts ->
        File.write!(Path.join(opts[:cd], "result.json"), Jason.encode!(%{"proposals" => proposals}))
        {:ok, ""}
      end)

      {:ok, _pass} = Learnings.curate_learnings(project)
    end

    assert [:conflict, :conflict, :merge, :promote, :retire, :retire, :rewrite] =
             Repo.all(
               from p in LearningProposal, where: p.project_id == ^project.id, order_by: p.action, select: p.action
             )

    refute Repo.get_by(Learning, rule: "Merged again")
  end

  test "a rule whose promotion's issue is not finished is marked in rules.md and not promoted again", %{
    project: project
  } do
    test = self()

    [filed, %Learning{id: canceled_id} = canceled] =
      for n <- 1..2, do: learning(project, %{rule: "Rule #{n}", kind: :convention})

    {:ok, %{identifier: identifier} = open} =
      Rail.Issues.create_issue(system_scope(), project, %{title: "A Credo check", description: "", origin: :curator})

    {:ok, closed} =
      Rail.Issues.create_issue(system_scope(), project, %{title: "A role prompt", description: "", origin: :curator})

    closed |> Ecto.Changeset.change(state: :canceled) |> Repo.update!()

    for {rule, issue} <- [{filed, open}, {canceled, closed}] do
      Repo.insert!(%LearningProposal{
        project_id: project.id,
        action: :promote,
        learning_id: rule.id,
        promote_to: :credo_check,
        status: :approved,
        issue_id: issue.id
      })
    end

    proposals =
      for rule <- [filed, canceled], do: %{"action" => "promote", "learning" => rule.id, "promote_to" => "credo_check"}

    expect(Tools, :run_agent, fn _role, _argv, opts ->
      send(test, {:rules, File.read!(Path.join(opts[:cd], "rules.md"))})
      File.write!(Path.join(opts[:cd], "result.json"), Jason.encode!(%{"proposals" => proposals}))
      {:ok, ""}
    end)

    {:ok, _pass} = Learnings.curate_learnings(project)

    assert_received {:rules, rules}
    assert rules =~ "Rule 1\n\nAlready being promoted: #{identifier} moves it into a lint check and is not finished."
    refute rules =~ "Rule 2\n\nAlready being promoted"

    assert [%LearningProposal{learning_id: ^canceled_id}] =
             Repo.all(from p in LearningProposal, where: p.project_id == ^project.id and p.status == :pending)
  end
end
