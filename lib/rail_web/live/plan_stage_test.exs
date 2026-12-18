defmodule RailWeb.Live.PlanStageTest do
  use RailWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Rail.Pipeline.Utils.BuildTask

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Issues.Schemas.IssueStage
  alias Rail.Learnings
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DesignOption
  alias Rail.Pipeline.Schemas.DocumentVersion
  alias Rail.Pipeline.Schemas.PlanComment
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Scope
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Users

  @plan """
  ## Implementation plan

  ### Approach

  All of it.

  ### Decisions

  - Decision: one module changes.

  ### Changes

  #### `lib/rail.ex`

  Does all of it.

  Why: it is where the change goes.

  ```elixir sketch
  def go, do: :ok
  ```

  ### Acceptance criteria

  - 1: `lib/rail.ex`

  ### Verification

  - `lib/rail_test.exs`: covers all of it.
  """

  setup %{conn: conn, project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :list_default_branch_paths, fn _project, paths -> if paths == [], do: MapSet.new() end)

    {:ok, user} =
      Users.register_oauth_user(%{
        github_id: "gh_plan_stage",
        login: "plan_stage",
        email: "plan_stage@example.com",
        admin: true
      })

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :plan)

    {:ok, issue} =
      Issues.create_issue(Scope.for_system(), project, %{
        origin: :form,
        title: "Plan Stage Issue",
        description: "Plan Stage Issue"
      })

    {:ok, task} = Pipeline.create_task(issue, :plan)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)
    bucket = stub_bucket()
    stub(Tools, :get_sandbox_file, fn _task, path -> File.read(path) end)

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        stage_outcome: :done,
        conversation_id: "sess_plan_stage",
        started_at: DateTime.utc_now()
      })

    {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Previews", description: "## Acceptance criteria\n\n- One\n"})
    {:ok, _plan} = Pipeline.save_plan(task, %{plan: @plan})

    %{conn: log_in_user(conn, user), user: user, task: task, run: run, bucket: bucket}
  end

  test "an approved plan reads as approved, its conversation readable but closed", %{
    conn: conn,
    user: user,
    task: task,
    run: run
  } do
    Pipeline.append_run_events(run.id, nil, ["[human:#{user.id}] Split the export from the import."])

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    assert has_element?(view, "#plan-chat textarea")

    {:ok, task} = Pipeline.update_task(task, %{stage: :split})
    Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [approved_at: DateTime.utc_now()])
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan&agent=plan")
    assert has_element?(view, "#review-item-plan[title='Plan: Approved']")
    assert has_element?(view, "#plan-chat #conversation-closed", "take messages")
    assert has_element?(view, "#plan-chat", "Split the export from the import.")
    refute has_element?(view, "#plan-chat textarea")

    view |> with_target("#conversation-tab-root") |> render_hook("send_chat", %{"message" => "Use semicolons."})
    refute Enum.any?(Pipeline.list_run_events(run), &(&1.line =~ "Use semicolons."))
  end

  test "the page has the ticket, the design and the plan, and no Split section", %{
    conn: conn,
    task: task
  } do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    assert has_element?(view, "#plan-section-ticket")
    assert has_element?(view, "#plan-section-design")
    assert has_element?(view, "#plan-section-plan #plan-plan")
    assert has_element?(view, "#plan-tab-plan")
    refute has_element?(view, "#plan-tab-split")
    refute has_element?(view, "#plan-section-split")

    assert ["plan-tab-ticket", "plan-tab-design", "plan-tab-plan"] ==
             view |> render() |> Floki.parse_document!() |> Floki.attribute("[data-qa='plan_tab']", "id")

    refute has_element?(view, "[data-qa='plan_tab_off']")
    refute has_element?(view, "#plan-ticket-from-issue")
  end

  test "a file a custom stage saved before Plan heads the tabs, saying when it was saved and which stages get it", %{
    conn: conn,
    task: task
  } do
    stages = [
      %IssueStage{stage: :custom, name: "Missing strings", prompt: "List the keys."},
      %IssueStage{stage: :plan},
      %IssueStage{stage: :engineer},
      %IssueStage{stage: :custom, name: "License check", prompt: "Check each license."},
      %IssueStage{stage: :review}
    ]

    Repo.preload(task, :issue).issue
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_embed(:stages, stages)
    |> Repo.update!()

    put_stage_output(task, 1, "Missing strings", "12 keys in `en.json` have no German entry.")
    put_stage_output(task, 4, "License check", "Not Plan's to show.")

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    assert ["plan-tab-stage-1", "plan-tab-ticket", "plan-tab-design", "plan-tab-plan"] ==
             view |> render() |> Floki.parse_document!() |> Floki.attribute("[data-qa='plan_tab']", "id")

    assert has_element?(view, "#plan-tab-stage-1", "Missing strings")
    assert has_element?(view, "#plan-earlier-stage-1", "Earlier stage")
    assert has_element?(view, "#plan-earlier-stage-1", "Plan, Implement, License check and Review get this file")
    assert has_element?(view, "#plan-earlier-stage-1 code", "en.json")
    refute has_element?(view, "#plan-section-stage-4")

    Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [plan: nil])
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    assert has_element?(view, "#plan-tab-stage-1[aria-selected='true']")
  end

  describe "a task whose workflow turned steps off" do
    setup %{task: task} do
      skipping = fn steps ->
        Repo.preload(task, :issue).issue |> Ecto.Changeset.change(skipped_steps: steps) |> Repo.update!()
      end

      %{skipping: skipping}
    end

    test "with Product off the Ticket tab is the issue, saying why, and its lines take no comment", %{
      conn: conn,
      task: task,
      skipping: skipping
    } do
      issue = skipping.([:product])
      issue |> Ecto.Changeset.change(description: "Update the **dependencies**.") |> Repo.update!()

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      assert has_element?(
               view,
               "#plan-ticket-from-issue",
               "Product is off for this workflow, so the issue's description is the ticket."
             )

      assert has_element?(view, "#plan-ticket-issue-title", "Plan Stage Issue")
      assert has_element?(view, "#plan-ticket-from-issue strong", "dependencies")
      refute has_element?(view, "[data-qa='plan_ticket']")
      refute has_element?(view, "[data-qa='plan_tab_off']")
    end

    test "with Design off the Design tab is marked off and says so", %{conn: conn, task: task, skipping: skipping} do
      skipping.([:design])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      assert has_element?(view, "#plan-tab-design #plan-tab-design-off[title='Off for this workflow']")
      assert has_element?(view, "#plan-design-off", "Off for this workflow")
      assert has_element?(view, "#plan-design-off", "This workflow turned Design off")
      refute has_element?(view, "#plan-design-pending")
      refute has_element?(view, "#plan-tab-plan-off")
    end

    test "with Architect off the Plan tab is marked off and the status asks for the ticket", %{
      conn: conn,
      task: task,
      skipping: skipping
    } do
      skipping.([:product, :architect])
      Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [plan: nil])

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      assert has_element?(view, "#plan-tab-plan-off")
      assert has_element?(view, "#plan-plan-off", "This workflow turned Architect off")
      assert has_element?(view, "#plan-plan-off", "Engineer builds from the issue.")
      refute has_element?(view, "#plan-plan-pending")
      assert has_element?(view, "[data-qa='task_status_chip']", "Review the ticket")
    end
  end

  test "every part is a panel on the page with only the opening one shown, and a tab switches in the browser alone", %{
    conn: conn,
    task: task
  } do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    assert has_element?(view, "#plan-section-plan[role='tabpanel']:not(.hidden) #plan-plan")
    assert has_element?(view, "#plan-section-ticket.hidden [data-qa='plan_ticket']")
    assert has_element?(view, "#plan-section-design.hidden")
    assert has_element?(view, "#plan-tab-plan[aria-selected='true']")
    assert has_element?(view, "#plan-tab-ticket[aria-selected='false']")

    doc = view |> render() |> Floki.parse_document!()

    for id <- ["ticket", "design", "plan"] do
      [click] = Floki.attribute(doc, "#plan-tab-#{id}", "phx-click")
      hidden = "#plan-panels-#{task.id} > [role='tabpanel']:not(#plan-section-#{id})"
      section = "#plan-section-#{id}"
      unselected = "#plan-tabs-#{task.id} > [role='tab']:not(#plan-tab-#{id})"
      tab = "#plan-tab-#{id}"

      assert [
               ["hide", %{"to" => ^hidden}],
               ["show", %{"to" => ^section, "display" => "block"}],
               ["set_attr", %{"to" => ^unselected, "attr" => ["aria-selected", "false"]}],
               ["set_attr", %{"to" => ^tab, "attr" => ["aria-selected", "true"]}]
             ] = Jason.decode!(click)
    end
  end

  test "after the first render the browser alone keeps which panel shows and which tab reads selected", %{
    conn: conn,
    task: task
  } do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    doc = view |> render() |> Floki.parse_document!()

    assert [_ticket, _design, _plan] =
             panels = Floki.attribute(doc, "#plan-panels-#{task.id} > [role='tabpanel']", "phx-mounted")

    assert Enum.all?(panels, &(Jason.decode!(&1) == [["ignore_attrs", %{"attrs" => ["class"]}]]))

    assert [_ticket, _design, _plan] = tabs = Floki.attribute(doc, "#plan-tabs-#{task.id} > [role='tab']", "phx-mounted")
    assert Enum.all?(tabs, &(Jason.decode!(&1) == [["ignore_attrs", %{"attrs" => ["aria-selected"]}]]))
  end

  test "a tab the page names opens in place of the one it would pick, and one it does not show is passed over", %{
    conn: conn,
    task: task
  } do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")
    send(view.pid, {:open_plan, %{tab: "design"}})
    _settled = render(view)

    assert has_element?(view, "#plan-tab-design[aria-selected='true']")
    assert has_element?(view, "#plan-section-design:not(.hidden)")

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=issue")
    send(view.pid, {:open_plan, %{tab: "split"}})
    _settled = render(view)

    assert has_element?(view, "#plan-tab-plan[aria-selected='true']")
  end

  test "the page opens on Ticket before a plan is saved, and a plan saved after leaves it there", %{
    conn: conn,
    task: task
  } do
    Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [plan: nil])
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    assert has_element?(view, "#plan-section-ticket:not(.hidden)")
    assert has_element?(view, "#plan-section-plan.hidden #plan-plan-pending")

    {:ok, _plan} = Pipeline.save_plan(task, %{plan: @plan})
    _settled = render(view)

    assert has_element?(view, "#plan-section-plan.hidden #plan-plan")
    assert has_element?(view, "#plan-section-ticket:not(.hidden)")
    assert has_element?(view, "#plan-tab-ticket[aria-selected='true']")
    assert has_element?(view, "#plan-tab-plan[aria-selected='false']")
  end

  test "while three options wait for a pick the page opens on Design, whose tab raises a hand through every save", %{
    conn: conn,
    task: task
  } do
    dir = Path.join(task.scratch_path, "design")
    File.mkdir_p!(dir)

    for key <- ["cards", "table", "timeline"] do
      File.write!(Path.join(dir, "#{key}.html"), "<h1>#{key}</h1>")
      {:ok, _option} = Pipeline.save_design_option(task, %{key: key, title: key, summary: "#{key}."})
    end

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    assert has_element?(view, "#plan-section-design:not(.hidden) #design-options")
    assert has_element?(view, "#plan-tab-design[aria-selected='true'] #plan-tab-design-waiting")
    refute has_element?(view, "#plan-tab-ticket [data-qa='plan_tab_waiting']")
    refute has_element?(view, "#plan-tab-plan [data-qa='plan_tab_waiting']")

    {:ok, _plan} = Pipeline.save_plan(task, %{plan: String.replace(@plan, "All of it.", "Revised.")})
    _settled = render(view)

    assert has_element?(view, "#plan-section-plan.hidden #plan-plan", "Revised.")
    assert has_element?(view, "#plan-section-design:not(.hidden)")
    assert has_element?(view, "#plan-tab-design-waiting")

    Repo.update_all(from(o in DesignOption, where: o.task_id == ^task.id and o.key == "table"),
      set: [picked_at: DateTime.utc_now()]
    )

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    refute has_element?(view, "#plan-tab-design-waiting")
    assert has_element?(view, "#plan-section-plan:not(.hidden)")
    assert has_element?(view, "#plan-section-design.hidden")
  end

  test "with four options and the run stopped, each has a tab, Design raises a hand, and picking the fourth keeps only it",
       %{conn: conn, task: task, run: run} do
    checkout = Path.join(task.scratch_path, "checkout")
    Enum.each([checkout, checkout <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: checkout})
    stub(Git, :get_or_create_checkout, fn _project, task -> {:ok, task.checkout_path} end)
    stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

    dir = Path.join(task.scratch_path, "design")
    File.mkdir_p!(dir)

    for key <- ["cards", "table", "timeline", "cards-table"] do
      File.write!(Path.join(dir, "#{key}.html"), "<h1>#{key}</h1>")
      {:ok, _option} = Pipeline.save_design_option(task, %{key: key, title: "Title #{key}", summary: "#{key}."})
    end

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    assert has_element?(view, "#plan-tab-design[aria-selected='true'] #plan-tab-design-waiting")
    refute has_element?(view, "[id^='design-tab-missing-']")

    for key <- ["cards", "table", "timeline", "cards-table"] do
      view |> element("#design-tab-#{key}") |> render_click()
      assert has_element?(view, "[role='tablist'][aria-label='Design options'] #design-tab-#{key}", "Title #{key}")
      assert has_element?(view, "#design-option-title", "Title #{key}")
      assert has_element?(view, "#design-comment-control #pick-design-#{key}", "Use this design")
      refute has_element?(view, "#pick-in-conversation")
    end

    view |> element("#pick-design-cards-table") |> render_click()

    assert %{picked: "cards-table", options: [%{key: "cards-table"}]} = Pipeline.read_design(task)
    assert Enum.any?(Pipeline.list_run_events(run), &(&1.line =~ "I picked Title cards-table (cards-table)."))
    refute has_element?(view, "#plan-tab-design-waiting")
    refute has_element?(view, "[role='tablist'][aria-label='Design options']")
    assert has_element?(view, "#plan-section-design #design-option-cards-table", "Picked")
  end

  test "a fourth option saved while two pages are open shows on both as a tab, without a reload", %{
    conn: conn,
    task: task
  } do
    dir = Path.join(task.scratch_path, "design")
    File.mkdir_p!(dir)

    for key <- ["cards", "table", "timeline", "cards-table"] do
      File.write!(Path.join(dir, "#{key}.html"), "<h1>#{key}</h1>")
    end

    for key <- ["cards", "table", "timeline"],
        do: {:ok, _option} = Pipeline.save_design_option(task, %{key: key, title: "Title #{key}", summary: "#{key}."})

    assert {:ok, one, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    assert {:ok, two, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    refute has_element?(two, "#design-tab-cards-table")

    {:ok, _option} =
      Pipeline.save_design_option(task, %{key: "cards-table", title: "Cards with a table", summary: "Both."})

    for view <- [one, two] do
      _settled = render(view)
      assert has_element?(view, "#design-tab-cards-table", "Cards with a table")
      assert has_element?(view, "#design-tab-cards", "Title cards")
      assert has_element?(view, "#plan-tab-design-waiting")
    end
  end

  test "a tab Plan is writing carries a spinner and no hand", %{conn: conn, task: task, run: run} do
    Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [ticket: nil, plan: nil])
    {:ok, _working} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    assert has_element?(view, "#plan-tab-ticket-working", "being written")
    assert has_element?(view, "#plan-tab-design-working")
    refute has_element?(view, "#plan-tab-plan-working")
    refute has_element?(view, "[data-qa='plan_tab_waiting']")
  end

  test "a child's Plan tab shows its approved part as a sheet, under a notice naming every child it waits on", %{
    conn: conn,
    project: project
  } do
    {:ok, parent_issue} = Issues.create_issue(system_scope(), project, %{origin: :form, title: "Work on the parent"})
    {:ok, parent} = Pipeline.create_task(parent_issue, :split)
    parent = Repo.preload(parent, [:issue, :project])

    [first, second, third] =
      for {builds_on, number} <- Enum.with_index([[], [], [1, 2]], 1) do
        attrs = %{origin: :form, title: "Child #{number}", parent: parent_issue}
        {:ok, issue} = Issues.create_issue(system_scope(), project, attrs)

        {:ok, child} =
          issue.project
          |> build_task(issue, %{stage: :engineer, split_position: number, builds_on: builds_on})
          |> Ecto.Changeset.put_change(:parent_task_id, parent.id)
          |> Repo.insert()

        Repo.preload(child, [:issue, :project])
      end

    on_exit(fn -> File.rm_rf(parent.scratch_path) end)

    Repo.insert!(%Round{
      task_id: third.id,
      number: 1,
      plan: sheet_plan(),
      approved_at: DateTime.utc_now(),
      ticket: %Round.Ticket{title: "A part", description: "Its criteria."}
    })

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{parent.id}?child=#{third.issue.identifier}&item=plan")

    assert has_element?(
             view,
             "#child-plan-waiting",
             "Starts when #{first.issue.identifier} and #{second.issue.identifier} merge."
           )

    assert has_element?(view, "#child-plan-approved", "Approved in #{parent_issue.identifier} · part 3 of 3")
    assert has_element?(view, "#child-plan #plan-sheet #plan-3-group-pipeline")
  end

  test "a plan in the new sections has no diagrams and no In this plan box, and reads its criteria off the ticket", %{
    conn: conn,
    task: task
  } do
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    assert has_element?(view, "#plan-plan #plan-sheet #plan-group-lib #plan-card-1", "lib/rail.ex")
    assert has_element?(view, "#plan-sheet [data-qa='plan_criterion']", "One")
    refute has_element?(view, "#plan-plan figure")
    refute has_element?(view, "#plan-summary")
    refute has_element?(view, "#plan-plan", "In this plan")
  end

  test "the plan's cards read New or Changed off the default branch, which a load with the same paths does not ask again",
       %{conn: conn, task: task} do
    {:ok, _plan} = Pipeline.save_plan(task, %{plan: sheet_plan()})

    expect(Git, :list_default_branch_paths, 2, fn %{github_repo: "example/test-seed"}, paths ->
      assert paths == [
               "lib/rail/pipeline.ex",
               "lib/rail/pipeline/actions/old_send_back.ex",
               "lib/rail/pipeline/actions/send_back_to_architect.ex",
               "lib/rail_web/live/review_stage.ex",
               "priv/repo/migrations/20261022000000_add_sent_back_note.exs"
             ]

      MapSet.new(["lib/rail/pipeline.ex"])
    end)

    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    assert has_element?(view, "#plan-card-1 [data-qa='plan_card_new']", "New")
    assert has_element?(view, "#plan-card-2 [data-qa='plan_card_changed']", "Changed")

    assert has_element?(
             view,
             "#plan-card-2 a[href='https://github.com/example/test-seed/blob/main/lib/rail/pipeline.ex']"
           )

    assert has_element?(view, "#plan-group-pipeline [data-qa='plan_group_count']", "1 new · 1 changed · 1 deleted")

    {:ok, _ticket} =
      Pipeline.save_plan(task, %{title: "Previews again", description: "## Acceptance criteria\n\n- One\n"})

    _settled = render(view)
    assert has_element?(view, "#plan-section-ticket", "Previews again")
    assert has_element?(view, "#plan-card-2 [data-qa='plan_card_changed']")
  end

  test "when the clone cannot say, the cards read neither New nor Changed and the groups count their files", %{
    conn: conn,
    task: task
  } do
    expect(Git, :list_default_branch_paths, 2, fn _project, ["lib/rail.ex"] -> nil end)
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    refute has_element?(view, "#plan-card-1 [data-qa='plan_card_new']")
    refute has_element?(view, "#plan-card-1 [data-qa='plan_card_changed']")
    refute has_element?(view, "#plan-card-1 [data-qa='plan_card_link']")
    assert has_element?(view, "#plan-group-lib [data-qa='plan_group_count']", "1 file")
  end

  test "a plan saved before its ticket still lays out, its criteria read by their numbers", %{conn: conn, task: task} do
    Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [ticket: nil])
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    assert has_element?(view, "#plan-sheet [data-qa='plan_criterion']", "Criterion 1")
    refute has_element?(view, "#plan-sheet [data-qa='plan_criterion']", "Not covered")
  end

  test "the + on an Approach paragraph, a decision, a card's prose, a sketch line and a criterion opens the box under it",
       %{conn: conn, task: task} do
    {:ok, _ticket} =
      Pipeline.save_plan(task, %{title: "Previews", description: "## Acceptance criteria\n\n- One\n- Two\n- Three\n"})

    {:ok, _plan} = Pipeline.save_plan(task, %{plan: sheet_plan()})
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    for {label, body} <- [
          {"Approach, paragraph 1", "Why EnterStage?"},
          {"Decisions, item 2", "Keep the history."},
          {"File 1, paragraph 1", "Idle how?"},
          {"File 1, why, paragraph 1", "Is there really none?"},
          {"File 1, sketch line 2", "Pass the note."},
          {"Criterion 2", "Nothing covers this."},
          {"Criterion 3", "Test it too."}
        ] do
      view |> element("#plan-sheet button[aria-label='Comment on #{label}']") |> render_click()
      assert has_element?(view, "#plan-sheet [data-qa='line_comments'] form[data-qa='document_comment_form']")
      view |> form("#plan-sheet [data-qa='document_comment_form']", %{"body" => body}) |> render_submit()

      line =
        view |> element("#plan-sheet button[aria-label='Comment on #{label}']") |> render() |> Floki.parse_fragment!()

      [key] = Floki.attribute(line, "phx-value-key")
      assert has_element?(view, "#line-plan-#{key} + [data-qa='line_comments'] [data-qa='document_comment']", body)
    end

    assert has_element?(view, "#plan-card-1 [data-qa='plan_card_sketch'][open]")
    assert has_element?(view, "#plan-criteria [data-qa='plan_criterion']", "Not covered")
  end

  test "a plan line's box takes a pasted picture, refuses a file that is not one, and saves a comment of it alone", %{
    conn: conn,
    user: user,
    task: task,
    bucket: bucket
  } do
    {:ok, _plan} = Pipeline.save_plan(task, %{plan: sheet_plan()})
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    box = "#plan-sheet [data-qa='document_comment_form']"

    view |> element("#plan-sheet button[aria-label='Comment on Approach, paragraph 1']") |> render_click()

    view
    |> file_input(box, :comment_images, [%{name: "notes.txt", content: "words", type: "text/plain"}])
    |> render_upload("notes.txt")

    view |> form(box) |> render_change(%{"_target" => ["comment_images"]})
    assert has_element?(view, "#{box} [role='alert']", "notes.txt is not a PNG, JPEG, GIF or WebP picture.")
    refute has_element?(view, "#plan-sheet [data-qa='document_comment_attachments']")

    view
    |> file_input(box, :comment_images, [%{name: "screen.png", content: "png bytes", type: "image/png"}])
    |> render_upload("screen.png")

    assert has_element?(view, "#plan-sheet [data-qa='document_comment_attachments'] [title='screen.png']")
    view |> form(box, %{"body" => ""}) |> render_submit()

    assert [%PlanComment{target: :plan, body: "", images: [file]}] =
             Pipeline.list_plan_comments(Scope.for_user(user), task)

    assert {"image/png", "png bytes"} = bucket_objects(bucket)["tasks/#{task.id}/attachments/#{file}"]
    refute has_element?(view, box)
    assert has_element?(view, "#plan-sheet [data-qa='comment-images'] img[src='/tasks/#{task.id}/attachments/#{file}']")
  end

  test "a plan line's Save waits on a picture still uploading, and a change that carries no words keeps what was typed",
       %{conn: conn, user: user, task: task} do
    {:ok, _plan} = Pipeline.save_plan(task, %{plan: sheet_plan()})
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    box = "#plan-sheet [data-qa='document_comment_form']"

    view |> element("#plan-sheet button[aria-label='Comment on Approach, paragraph 1']") |> render_click()
    view |> form(box, %{"body" => "See the screen."}) |> render_change()

    view |> with_target("#plan-stage") |> render_change("change_plan_comment", %{})
    assert view |> element("#{box} textarea") |> render() =~ "See the screen."

    picture =
      file_input(view, box, :comment_images, [%{name: "screen.png", content: "png bytes!", type: "image/png"}])

    render_upload(picture, "screen.png", 50)
    view |> form(box, %{"body" => "See the screen."}) |> render_submit()

    assert [] = Pipeline.list_plan_comments(Scope.for_user(user), task)
    assert has_element?(view, box)

    render_upload(picture, "screen.png", 50)
    view |> form(box, %{"body" => "See the screen."}) |> render_submit()

    assert [%PlanComment{body: "See the screen.", images: [_file]}] =
             Pipeline.list_plan_comments(Scope.for_user(user), task)

    refute has_element?(view, box)
  end

  test "a box opened on another line leaves the pictures waiting in the last one behind", %{
    conn: conn,
    user: user,
    task: task
  } do
    {:ok, _plan} = Pipeline.save_plan(task, %{plan: sheet_plan()})
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
    box = "#plan-sheet [data-qa='document_comment_form']"

    view |> element("#plan-sheet button[aria-label='Comment on Approach, paragraph 1']") |> render_click()

    view
    |> file_input(box, :comment_images, [%{name: "screen.png", content: "png bytes", type: "image/png"}])
    |> render_upload("screen.png")

    view |> element("#plan-sheet button[aria-label='Comment on Decisions, item 2']") |> render_click()
    refute has_element?(view, "#plan-sheet [data-qa='document_comment_attachments']")

    view |> form(box, %{"body" => "Keep the history."}) |> render_submit()
    assert [%PlanComment{body: "Keep the history.", images: []}] = Pipeline.list_plan_comments(Scope.for_user(user), task)
  end

  describe "rules a plan cites" do
    setup %{task: task, project: project} do
      %Learning{id: rule_id} =
        rule = learning(project, %{rule: "Every write is broadcast after it commits", kind: :convention})

      plan =
        sheet_plan()
        |> String.replace(
          "Why: the button is on the Review screen.",
          "Why: the button is on the Review screen, `#{rule_id}`."
        )
        |> String.replace("- Decision: the note is kept", "- Decision: as `#{rule_id}` says, the note is kept")

      {:ok, _plan} = Pipeline.save_plan(task, %{plan: plan})
      %{rule: rule}
    end

    test "a card's Why citing a rule draws its kind, status, text and a link to it, and a Why citing none draws no rule",
         %{conn: conn, task: task, rule: %Learning{id: rule_id}} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      assert has_element?(view, "#plan-group-web [data-qa='plan_card_why']", "the button is on the Review screen")

      assert has_element?(
               view,
               "#plan-group-web [data-qa='plan_cited_rule']",
               "Every write is broadcast after it commits"
             )

      assert has_element?(view, "#plan-group-web [data-qa='plan_cited_rule'] [data-qa='learning-kind']", "Convention")
      assert has_element?(view, "#plan-group-web [data-qa='plan_cited_rule'] [data-qa='learning-status']", "Active")

      assert has_element?(
               view,
               "#plan-group-web [data-qa='plan_cited_rule'] a[href='/learnings/#{rule_id}']",
               "Open rule"
             )

      assert has_element?(view, "#plan-group-pipeline [data-qa='plan_card_why']", "no existing action moves a task back")
      refute has_element?(view, "#plan-group-pipeline [data-qa='plan_cited_rule']")
      refute has_element?(view, "#plan-group-migrations [data-qa='plan_cited_rule']")

      assert [_cited] =
               view |> render() |> Floki.parse_document!() |> Floki.find("#plan-decisions [data-qa='plan_cited_rule']")
    end

    test "a tester reads each cited rule with no link to Learnings", %{conn: conn, user: user, task: task} do
      {:ok, _user} = Users.update_user(system_scope(), user, %{roles: [:tester]})
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      assert has_element?(
               view,
               "#plan-group-web [data-qa='plan_cited_rule']",
               "Every write is broadcast after it commits"
             )

      assert has_element?(
               view,
               "#plan-decisions [data-qa='plan_cited_rule']",
               "Every write is broadcast after it commits"
             )

      refute has_element?(view, "#plan-sheet a[href^='/learnings']")
    end

    test "a cited rule retired while the Plan tab is open reads Retired without a reload", %{
      conn: conn,
      task: task,
      rule: rule
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      assert has_element?(view, "#plan-group-web [data-qa='plan_cited_rule'] [data-qa='learning-status']", "Active")

      {:ok, _retired} = Learnings.retire_learning(Scope.for_system(), rule)
      _settled = render(view)

      assert has_element?(view, "#plan-group-web [data-qa='plan_cited_rule'] [data-qa='learning-status']", "Retired")

      assert has_element?(
               view,
               "#plan-group-web [data-qa='plan_cited_rule']",
               "Every write is broadcast after it commits"
             )
    end
  end

  test "a plan written straight to its round, its cards with no Why, lays out with every card as before", %{
    conn: conn,
    task: task
  } do
    plan =
      sheet_plan()
      |> String.replace(~r/Why: .*\n\n/, "")
      |> String.replace("- Decision: the note is kept", "- Decision: as `lrn_...` says, the note is kept")

    Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [plan: plan])
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    assert [_one, _two, _three, _four, _five] =
             view |> render() |> Floki.parse_document!() |> Floki.find("#plan-sheet [data-qa='plan_card']")

    assert has_element?(view, "#plan-decisions [data-qa='plan_decision']", "as lrn_... says, the note is kept")
    refute has_element?(view, "#plan-sheet [data-qa='plan_card_why']")
    refute has_element?(view, "#plan-sheet [data-qa='plan_cited_rule']")
  end

  describe "reviewed cards" do
    setup %{task: task} do
      {:ok, _plan} = Pipeline.save_plan(task, %{plan: sheet_plan()})
      %{path: "lib/rail/pipeline/actions/send_back_to_architect.ex"}
    end

    test "marking a card collapses it and moves both counts, and a second click on the same state changes nothing", %{
      conn: conn,
      user: user,
      task: task,
      path: path
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      assert has_element?(view, "#plan-reviewed-count", "0 of 5 reviewed")
      assert has_element?(view, "#plan-card-1", "Refuses unless the task is at :review and idle.")

      toggle = element(view, "#plan-card-1 [data-qa='plan_card_reviewed']")
      [digest] = toggle |> render() |> Floki.parse_fragment!() |> Floki.attribute("button", "phx-value-digest")
      render_click(toggle)

      assert has_element?(view, "#plan-card-1 [data-qa='plan_card_reviewed'][aria-pressed='true']")
      refute has_element?(view, "#plan-card-1", "Refuses unless the task is at :review and idle.")
      refute has_element?(view, "#plan-card-1 [data-qa='plan_card_sketch']")
      assert has_element?(view, "#plan-reviewed-count", "1 of 5 reviewed")
      assert has_element?(view, "#plan-group-pipeline [data-qa='plan_group_reviewed']", "1 of 3 reviewed")
      assert has_element?(view, "#plan-group-web [data-qa='plan_group_reviewed']", "0 of 1 reviewed")

      click = fn reviewed ->
        render_click(with_target(view, "#plan-stage"), "toggle_plan_file_reviewed", %{
          "path" => path,
          "digest" => digest,
          "reviewed" => reviewed
        })
      end

      click.("true")
      assert Git.list_viewed_files(user_scope(user: user), task, :plan) == %{path => digest}
      assert has_element?(view, "#plan-reviewed-count", "1 of 5 reviewed")

      view |> element("#plan-card-1 [data-qa='plan_card_reviewed']") |> render_click()
      click.("false")

      assert Git.list_viewed_files(user_scope(user: user), task, :plan) == %{}
      assert has_element?(view, "#plan-card-1 [data-qa='plan_card_reviewed'][aria-pressed='false']")
      assert has_element?(view, "#plan-card-1", "Refuses unless the task is at :review and idle.")
      assert has_element?(view, "#plan-reviewed-count", "0 of 5 reviewed")
    end

    test "a path that is not one of the plan's cards is ignored", %{conn: conn, user: user, task: task} do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      render_click(with_target(view, "#plan-stage"), "toggle_plan_file_reviewed", %{
        "path" => "lib/rail/not_in_the_plan.ex",
        "digest" => "any",
        "reviewed" => "true"
      })

      assert Git.list_viewed_files(user_scope(user: user), task, :plan) == %{}
      assert has_element?(view, "#plan-reviewed-count", "0 of 5 reviewed")
    end

    test "the marks are the reader's own: a reload keeps them and a teammate sees only theirs", %{
      conn: conn,
      task: task
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      view |> element("#plan-card-1 [data-qa='plan_card_reviewed']") |> render_click()

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      assert has_element?(view, "#plan-card-1 [data-qa='plan_card_reviewed'][aria-pressed='true']")
      assert has_element?(view, "#plan-reviewed-count", "1 of 5 reviewed")

      {:ok, teammate} =
        Users.register_oauth_user(%{
          github_id: "gh_plan_stage_teammate",
          login: "plan_stage_teammate",
          email: "plan_stage_teammate@example.com",
          admin: true
        })

      assert {:ok, theirs, _html} = live(log_in_user(build_conn(), teammate), ~p"/tasks/#{task.id}?item=plan")
      assert has_element?(theirs, "#plan-card-1 [data-qa='plan_card_reviewed'][aria-pressed='false']")
      assert has_element?(theirs, "#plan-reviewed-count", "0 of 5 reviewed")

      theirs |> element("#plan-card-4 [data-qa='plan_card_reviewed']") |> render_click()

      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      assert has_element?(view, "#plan-card-4 [data-qa='plan_card_reviewed'][aria-pressed='false']")
    end

    test "a revision that changes a reviewed card opens it unmarked saying so, and leaves an unchanged one reviewed", %{
      conn: conn,
      task: task
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      view |> element("#plan-card-1 [data-qa='plan_card_reviewed']") |> render_click()
      view |> element("#plan-card-4 [data-qa='plan_card_reviewed']") |> render_click()
      assert has_element?(view, "#plan-reviewed-count", "2 of 5 reviewed")
      refute has_element?(view, "[data-qa='plan_card_revised']")

      revised = String.replace(sheet_plan(), "Refuses unless the task is at `:review` and idle.", "Refuses unless idle.")
      {:ok, _plan} = Pipeline.save_plan(task, %{plan: revised})
      _settled = render(view)

      assert has_element?(view, "#plan-card-1[data-state='revised']")
      assert has_element?(view, "#plan-card-1 [data-qa='plan_card_revised']", "Revised since you reviewed it.")
      assert has_element?(view, "#plan-card-1 [data-qa='plan_card_reviewed'][aria-pressed='false']")
      assert has_element?(view, "#plan-card-1", "Refuses unless idle.")
      assert has_element?(view, "#plan-card-4[data-state='reviewed']")
      refute has_element?(view, "#plan-card-4 [data-qa='plan_card_revised']")
      assert has_element?(view, "#plan-reviewed-count", "1 of 5 reviewed")
      assert has_element?(view, "#plan-group-pipeline [data-qa='plan_group_reviewed']", "0 of 3 reviewed")

      view |> element("#plan-card-1 [data-qa='plan_card_reviewed']") |> render_click()
      assert has_element?(view, "#plan-card-1[data-state='reviewed']")
      assert has_element?(view, "#plan-reviewed-count", "2 of 5 reviewed")
    end

    test "a reviewed card keeps the reader's comments and an open box under its header, each naming its line", %{
      conn: conn,
      task: task
    } do
      assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

      view |> element("#plan-sheet button[aria-label='Comment on File 1, paragraph 1']") |> render_click()
      view |> form("#plan-sheet [data-qa='document_comment_form']", %{"body" => "Idle how?"}) |> render_submit()
      view |> element("#plan-sheet button[aria-label='Comment on File 1, signature line 1']") |> render_click()

      view |> element("#plan-card-1 [data-qa='plan_card_reviewed']") |> render_click()

      refute has_element?(view, "#plan-card-1", "Refuses unless the task is at :review and idle.")
      assert has_element?(view, "#plan-card-1 [data-qa='document_comment']", "Idle how?")
      assert has_element?(view, "#plan-card-1 [data-qa='document_comment_line']", "File 1, paragraph 1")
      assert has_element?(view, "#plan-card-1 [data-qa='document_comment_form']")
      assert has_element?(view, "#plan-card-1 [data-qa='document_comment_box_line']", "File 1, signature line 1")

      view |> element("#plan-card-1 button[aria-label='Comment on File 1']") |> render_click()
      view |> form("#plan-card-1 [data-qa='document_comment_form']", %{"body" => "Rename it."}) |> render_submit()
      assert has_element?(view, "#plan-card-1 [data-qa='document_comment']", "Rename it.")
    end
  end

  test "a plan saved before this change, diagrams and all, shows as lines that take a comment", %{
    conn: conn,
    task: task
  } do
    old =
      "## Implementation plan\n\n### Approach\n\nExtend it.\n\n### Change diagram\n\n```mermaid\nflowchart LR\n  A --> B\n```\n\n" <>
        "### File-level changes\n\n- `lib/rail.ex`: extends it.\n\n### Verification\n\n- Works."

    Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [plan: old])
    assert {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")

    refute has_element?(view, "#plan-sheet")
    assert has_element?(view, "#plan-plan [data-kind='code']", "A --> B")

    view |> element("#plan-plan button[aria-label='Comment on Code line 2']") |> render_click()
    view |> form("#plan-plan [data-qa='document_comment_form']", %{"body" => "Which B?"}) |> render_submit()
    assert has_element?(view, "#plan-plan [data-kind='code'] [data-qa='document_comment']", "Which B?")
  end

  describe "a sent comment opened from Comments" do
    setup %{conn: conn, task: task} do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      view |> element("#plan-sheet button[aria-label='Comment on Approach, paragraph 1']") |> render_click()
      view |> form("#plan-sheet [data-qa='document_comment_form']", %{"body" => "All of what?"}) |> render_submit()
      [%PlanComment{id: id}] = Repo.all(from c in PlanComment, where: c.task_id == ^task.id)
      Repo.update_all(from(c in PlanComment, where: c.id == ^id), set: [status: :sent, updated_at: DateTime.utc_now()])
      %{id: id}
    end

    test "shows the plan as it read under a bar naming who commented and when, with the comment on its line and no +, " <>
           "then What changed after lists the revision, and Latest goes back to the plan as it is now",
         %{conn: conn, task: task, id: id} do
      {:ok, _same} = Pipeline.save_plan(task, %{plan: @plan})
      {:ok, _revised} = Pipeline.save_plan(task, %{plan: String.replace(@plan, "All of it.", "Half of it.")})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")

      view |> element("#comment-#{id}") |> render_click()
      assert_patch(view)

      assert has_element?(view, "#plan-section-plan:not(.hidden) #as-of-bar", "The plan as it read at")
      assert has_element?(view, "#as-of-bar", "when you commented. Read-only.")
      assert has_element?(view, "#plan-plan", "All of it.")
      refute has_element?(view, "#plan-plan", "Half of it.")
      assert has_element?(view, "#plan-plan [data-qa='line_comments'] #document-comment-#{id}[data-sent]", "All of what?")
      assert has_element?(view, "#document-comment-#{id}", "plan_stage")
      refute has_element?(view, "#plan-section-plan [data-qa='line_comment_add']")
      refute has_element?(view, "#plan-section-plan [data-qa='plan_card_reviewed']")
      assert has_element?(view, "#plan-section-ticket [data-qa='line_comment_add']")
      refute has_element?(view, "#as-of-revision")

      view |> element("#as-of-view-after") |> render_click()

      assert has_element?(view, "#as-of-view-after[aria-pressed='true']", "What changed after")
      assert has_element?(view, "#as-of-revision", "Revised by Plan")
      assert has_element?(view, "#as-of-revision", "1 line removed, 1 added")
      assert has_element?(view, "#what-changed [data-change='removed']", "All of it.")
      assert has_element?(view, "#what-changed [data-change='removed'] #document-comment-#{id}")
      assert has_element?(view, "#what-changed [data-change='added']", "Half of it.")
      refute has_element?(view, "#what-changed [data-change='added'] #document-comment-#{id}")
      refute has_element?(view, "#plan-plan")

      view |> element("#as-of-latest") |> render_click()

      refute has_element?(view, "#as-of-bar")
      assert has_element?(view, "#plan-plan", "Half of it.")
      assert has_element?(view, "#plan-section-plan [data-qa='line_comment_add']")
      assert has_element?(view, "#plan-section-plan [data-qa='plan_card_reviewed']")

      view |> with_target("#plan-stage") |> render_click("as_of_latest", %{})
      assert has_element?(view, "#plan-plan", "Half of it.")
    end

    test "reads Not revised since until the agent saves a change, which fills in What changed after without a reload " <>
           "while the plan shown stays as it read",
         %{conn: conn, task: task, id: id} do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")
      view |> element("#comment-#{id}") |> render_click()
      assert_patch(view)

      assert has_element?(view, "#as-of-view-after[disabled]", "Not revised since")
      refute has_element?(view, "#as-of-waiting")

      {:ok, _same} = Pipeline.save_plan(task, %{plan: @plan})
      _settled = render(view)
      assert has_element?(view, "#as-of-view-after[disabled]", "Not revised since")

      {:ok, _revised} = Pipeline.save_plan(task, %{plan: String.replace(@plan, "All of it.", "Half of it.")})
      _settled = render(view)

      refute has_element?(view, "#as-of-view-after[disabled]")
      assert has_element?(view, "#as-of-view-after", "What changed after")
      assert has_element?(view, "#plan-plan", "All of it.")
      refute has_element?(view, "#plan-plan", "Half of it.")
    end

    test "while Plan works and nothing revised the plan, the bar says its next save shows there", %{
      conn: conn,
      task: task,
      run: run,
      id: id
    } do
      {:ok, _working} = Pipeline.update_run(run, %{status: :running, stage_outcome: :in_progress})
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")
      view |> element("#comment-#{id}") |> render_click()
      assert_patch(view)

      assert has_element?(view, "#as-of-waiting", "Plan is working on the comments. Its next save shows here.")
    end

    test "the reader's own unsent comment, and one left before versions were kept, open the plan as it is now", %{
      conn: conn,
      task: task,
      id: id
    } do
      Repo.update_all(from(c in PlanComment, where: c.id == ^id), set: [status: :unsent])

      {:ok, _revised} =
        Pipeline.save_plan(task, %{plan: String.replace(@plan, "Decision: one module", "Decision: a module")})

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")

      view |> element("#comment-#{id}") |> render_click()
      assert_patch(view)

      refute has_element?(view, "#as-of-bar")
      assert has_element?(view, "#plan-plan", "a module changes")
      assert has_element?(view, "#plan-section-plan [data-qa='line_comment_add']")

      Repo.update_all(from(c in PlanComment, where: c.id == ^id), set: [status: :sent, document_version_id: nil])
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")
      view |> element("#comment-#{id}") |> render_click()
      assert_patch(view)

      refute has_element?(view, "#as-of-bar")
      assert has_element?(view, "#plan-plan", "a module changes")
    end

    test "a ticket revised once the plan was approved, by the next round's plan, names the Review lead", %{
      conn: conn,
      task: task,
      user: user
    } do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      view |> element("#plan-ticket button[aria-label='Comment on Criterion 1']") |> render_click()
      view |> form("#plan-ticket [data-qa='document_comment_form']", %{"body" => "One what?"}) |> render_submit()
      [%PlanComment{id: id}] = Pipeline.list_plan_comments(Scope.for_user(user), task)
      Repo.update_all(from(c in PlanComment, where: c.id == ^id), set: [status: :sent, updated_at: DateTime.utc_now()])
      Repo.update_all(from(r in Round, where: r.task_id == ^task.id), set: [approved_at: DateTime.utc_now()])

      {:ok, _amended} =
        task
        |> DocumentVersion.changeset(%{
          target: :ticket,
          fields: %{title: "Previews", description: "## Acceptance criteria\n\n- Two\n"}
        })
        |> Repo.insert()

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")
      view |> element("#comment-#{id}") |> render_click()
      assert_patch(view)
      view |> element("#as-of-view-after") |> render_click()

      assert has_element?(view, "#as-of-revision", "Revised by the Review lead")
      assert has_element?(view, "#what-changed [data-change='added']", "Two")
    end

    test "a ticket comment opens the ticket as it read, and What changed after lists the ticket's revision", %{
      conn: conn,
      task: task,
      user: user
    } do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=plan")
      view |> element("#plan-ticket button[aria-label='Comment on Criterion 1']") |> render_click()
      view |> form("#plan-ticket [data-qa='document_comment_form']", %{"body" => "One what?"}) |> render_submit()
      [%PlanComment{id: id}] = Pipeline.list_plan_comments(Scope.for_user(user), task)
      Repo.update_all(from(c in PlanComment, where: c.id == ^id), set: [status: :sent, updated_at: DateTime.utc_now()])

      {:ok, _revised} =
        Pipeline.save_plan(task, %{title: "Previews open", description: "## Acceptance criteria\n\n- One page\n"})

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}?item=comments")
      view |> element("#comment-#{id}") |> render_click()
      assert_patch(view)

      assert has_element?(view, "#plan-section-ticket:not(.hidden) #as-of-bar", "The ticket as it read at")
      assert has_element?(view, "#plan-ticket-title", "Previews")
      refute has_element?(view, "#plan-ticket", "Previews open")
      assert has_element?(view, "#plan-ticket [data-qa='line_comments'] #document-comment-#{id}", "One what?")
      refute has_element?(view, "#plan-section-ticket [data-qa='line_comment_add']")
      assert has_element?(view, "#plan-section-plan [data-qa='line_comment_add']")

      view |> element("#as-of-view-after") |> render_click()

      assert has_element?(view, "#as-of-revision", "2 lines removed, 2 added")
      assert has_element?(view, "#what-changed [data-change='removed']", "Previews")
      assert has_element?(view, "#what-changed [data-change='added']", "Previews open")
      assert has_element?(view, "#what-changed [data-change='removed'] #document-comment-#{id}", "One what?")
      refute has_element?(view, "#plan-ticket")

      view |> element("#as-of-view-read") |> render_click()
      assert has_element?(view, "#plan-ticket")
    end
  end
end
