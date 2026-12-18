defmodule Rail.Pipeline.Actions.SavePlanTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Learnings.Schemas.Learning
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DesignOption
  alias Rail.Pipeline.Schemas.DocumentVersion
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @plan """
  ## Implementation plan

  ### Approach

  Extend the module.

  ### Decisions

  - Decision: one module changes.

  ### Changes

  #### `lib/rail.ex`

  Extends the module.

  Why: it is where the change goes.

  ```elixir sketch
  def go, do: :ok
  ```

  ### Acceptance criteria

  - 1: `lib/rail.ex`

  ### Verification

  - `lib/rail_test.exs`: covers the extension.
  """

  setup %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{
        origin: :form,
        title: "Issue",
        description: "Save Plan",
        priority: :high,
        estimate: 3
      })

    {:ok, %Task{} = task} = Pipeline.create_task(issue, :plan)
    options = [%{"key" => "rows", "title" => "Charts in the row"}, %{"key" => "panel", "title" => "Usage panel"}]
    write_options = fn -> put_design(task, options) end

    %{task: task, write_options: write_options}
  end

  describe "the ticket" do
    test "the first save starts round 1 with the ticket, the issue's priority and estimate, and no plan, and is broadcast",
         %{task: %Task{id: task_id} = task} do
      Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")

      assert {:ok,
              %Round{
                number: 1,
                plan: nil,
                plan_version: 1,
                design: nil,
                ticket: %{title: "Usage charts", description: "Show usage.", priority: :high, estimate: 3}
              }} = Pipeline.save_plan(task, %{"title" => " Usage charts ", "description" => "Show usage.\n"})

      assert %Round{
               plan: nil,
               approved_at: nil,
               plan_saved_at: %DateTime{},
               ticket: %{title: "Usage charts", description: "Show usage.", priority: :high, estimate: 3}
             } = Pipeline.read_plan(task)

      assert_received {:output_saved, ^task_id}
    end

    test "a later save keeps the parts it leaves out and replaces the parts it gives", %{task: task} do
      {:ok, _first} = Pipeline.save_plan(task, %{title: "Usage charts", description: "Show usage.", priority: "low"})

      assert {:ok, %Round{number: 1, plan_version: 2, ticket: %{title: "Usage charts", priority: :low, estimate: 8}}} =
               Pipeline.save_plan(task, %{estimate: 8, priority: nil})

      assert {:ok, %Round{ticket: %{title: "Usage charts", description: "Show usage.", priority: :low, estimate: 8}}} =
               Pipeline.save_plan(task, %{plan: @plan})
    end

    test "a save with no ticket, or a ticket in the wrong shape, is refused and leaves the last good save", %{task: task} do
      assert {:error, missing} = Pipeline.save_plan(task, %{plan: @plan})
      assert %{ticket: %{title: ["can't be blank"], description: ["can't be blank"]}} = errors_on(missing)
      assert Pipeline.read_plan(task) == nil

      {:ok, _good} = Pipeline.save_plan(task, %{title: "Usage charts", description: "Show usage."})

      assert {:error, wrong} =
               Pipeline.save_plan(task, %{title: "Usage\ncharts", description: " ", priority: "soon", estimate: -1})

      assert %{
               ticket: %{
                 title: ["must be one line"],
                 description: ["can't be blank"],
                 priority: ["is invalid"],
                 estimate: ["must be zero or more"]
               }
             } = errors_on(wrong)

      assert %Round{ticket: %{title: "Usage charts", description: "Show usage."}} = Pipeline.read_plan(task)
    end
  end

  describe "the implementation plan" do
    setup %{task: %Task{id: task_id} = task} do
      {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Usage charts", description: "Show usage."})
      Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")
      %{plan: String.trim(@plan)}
    end

    test "a plan in the sections from before cards, diagrams and all, is refused naming the ones it needs", %{
      task: task
    } do
      plan = """
      ## Implementation plan

      ### Approach

      Extend the module.

      ### Change diagram

      ```mermaid
      flowchart LR
        A["Rail"]
      ```

      ### File-level changes

      - `lib/rail.ex`: extends the module.

      ### Program design

      #### `Rail`

      `lib/rail.ex`

      ### Verification

      - `lib/rail_test.exs`: covers it.
      """

      assert {:error, changeset} = Pipeline.save_plan(task, %{plan: plan})
      assert %{plan: [diagram | _rest] = errors} = errors_on(changeset)
      assert diagram =~ "has a `### Change diagram` section, but the sections are `### Approach`, `### Data changes`"
      assert "is missing its `### Changes` section" in errors
      assert %Round{plan: nil} = Pipeline.read_plan(task)
    end

    test "a plan under the heading is saved on the round, trimmed, where read_plan reads it, and broadcast",
         %{task: %Task{id: task_id} = task, plan: plan} do
      assert {:ok, %Round{plan: ^plan, plan_version: 2, design: nil}} = Pipeline.save_plan(task, %{plan: @plan})

      assert %Round{plan: ^plan, plan_saved_at: %DateTime{}, design: nil} = Pipeline.read_plan(task)
      assert_received {:output_saved, ^task_id}
    end

    test "a save that changes nothing leaves a sent plan sent, and one that changes it takes it back and tells Overview",
         %{task: %Task{id: task_id} = task, plan: plan, write_options: write_options} do
      write_options.()
      saved = %{"title" => "Issue", "description" => "Save Plan", "plan" => @plan, "design" => "rows"}
      {:ok, round} = Pipeline.save_plan(task, saved)
      %Round{plan_version: version, plan_saved_at: saved_at} = round |> Round.ready_changeset(nil) |> Repo.update!()
      Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")

      assert {:ok, %Round{ready_at: %DateTime{}, plan_version: ^version, plan_saved_at: ^saved_at}} =
               Pipeline.save_plan(task, saved)

      assert {:ok, %Round{ready_at: %DateTime{}, plan_version: ^version}} =
               Pipeline.save_plan(task, %{"plan" => @plan, "design" => "rows", "record_demo" => false})

      changed = String.replace(plan, "Extend the module.", "Replace the module.")

      assert {:ok, %Round{ready_at: nil, ready_by_id: nil}} =
               Pipeline.save_plan(task, %{saved | "plan" => changed})

      assert %Round{ready_at: nil} = Pipeline.read_plan(task)
      assert_received {:pipeline_changed, ^task_id}
    end

    test "a blank plan, or one without the heading, is refused and leaves the earlier plan", %{task: task, plan: plan} do
      {:ok, _first} = Pipeline.save_plan(task, %{plan: @plan})

      assert {:error, blank} = Pipeline.save_plan(task, %{plan: "   "})
      assert %{plan: ["can't be blank"]} = errors_on(blank)

      assert {:error, unheaded} =
               Pipeline.save_plan(task, %{plan: String.replace(@plan, "## Implementation plan", "# Plan")})

      assert %{plan: ["must open with the `## Implementation plan` heading"]} = errors_on(unheaded)

      assert {:error, listed} = Pipeline.save_plan(task, %{plan: ["## Implementation plan"]})
      assert %{plan: ["is invalid"]} = errors_on(listed)

      assert %Round{plan: ^plan} = Pipeline.read_plan(task)
    end

    test "a plan whose sections are off is refused with what to fix, and leaves the earlier plan",
         %{task: task, plan: plan} do
      {:ok, _first} = Pipeline.save_plan(task, %{plan: @plan})

      refused = fn plan ->
        assert {:error, changeset} = Pipeline.save_plan(task, %{plan: plan})
        errors_on(changeset).plan
      end

      assert [
               "has text between `## Implementation plan` and `### Approach`; every part of the plan goes under its section"
             ] =
               refused.(String.replace(@plan, "### Approach\n", "Before it all.\n\n### Approach\n"))

      assert ["has a `### Risks` section, but the sections are " <> _titles] =
               refused.(@plan <> "\n### Risks\n\n- None.\n")

      assert ["has `### Verification` more than once"] =
               refused.(@plan <> "\n### Verification\n\n- `lib/more_test.exs`: more.\n")

      assert ["is missing its `### Verification` section"] =
               refused.(String.replace(@plan, ~r/### Verification.*\z/s, ""))

      swapped = String.replace(@plan, ~r/(### Changes.*?)(### Acceptance criteria.*?)(### Verification)/s, "\\2\\1\\3")
      assert ["has its sections out of order; they go " <> _titles] = refused.(swapped)

      assert ["has a line under `### Decisions` that is not a bullet starting `Decision:`" <> _rest] =
               refused.(String.replace(@plan, "- Decision: one", "- One"))

      assert ["lists `lib/rail.ex` more than once under `### Changes`; give each file one card"] =
               refused.(
                 String.replace(
                   @plan,
                   "### Acceptance criteria",
                   "#### `lib/rail.ex`\n\nAgain.\n\n```elixir sketch\ndef again, do: :ok\n```\n\n### Acceptance criteria"
                 )
               )

      assert ["has no `sketch` block under `#### `lib/rail.ex``; give the card one fenced block marked `sketch`" <> _rest] =
               refused.(String.replace(@plan, ~r/```elixir sketch\n.*?```\n/s, ""))

      assert ["has a line under `### Acceptance criteria` that is not a bullet starting with the number" <> _rest] =
               refused.(String.replace(@plan, "- 1: `lib/rail.ex`", "- `lib/rail.ex`"))

      assert %Round{plan: ^plan} = Pipeline.read_plan(task)
    end

    test "a plan citing a rule not in force in its project is refused naming it, and leaves the earlier plan", %{
      task: task,
      plan: plan,
      project: project,
      github_project: github_project
    } do
      {:ok, _first} = Pipeline.save_plan(task, %{plan: @plan})
      %Learning{id: elsewhere} = learning(github_project, %{rule: "Another project's", kind: :convention})
      %Learning{id: proposed} = learning(project, %{rule: "Not yet", kind: :convention}, status: :proposed)

      %Learning{id: retired} =
        learning(project, %{rule: "Gone", kind: :convention}, status: :retired, retired_at: DateTime.utc_now())

      for id <- [elsewhere, proposed, retired, "lrn_01m7tj53pk5a9sen7g4bwxstsf", "lrn_...", "lrn_Typo"] do
        cited = String.replace(@plan, "Why: it is where the change goes.", "Why: as `#{id}` says.")

        expected =
          "cites `#{id}`, which is not a rule in force in this project; cite only ids your brief or " <>
            "`knowledge_search` gave you"

        assert {:error, changeset} = Pipeline.save_plan(task, %{plan: cited})
        assert %{plan: [^expected]} = errors_on(changeset)
      end

      assert %Round{plan: ^plan} = Pipeline.read_plan(task)
    end

    test "a plan citing an unknown rule with a card that has no Why is refused for both at once", %{task: task} do
      plan =
        @plan
        |> String.replace("Why: it is where the change goes.\n", "")
        |> String.replace("- Decision: one module changes.", "- Decision: one module, `lrn_01m7tj53pk5a9sen7g4bwxstsf`.")

      assert {:error, changeset} = Pipeline.save_plan(task, %{plan: plan})

      assert %{
               plan: [
                 "cites `lrn_01m7tj53pk5a9sen7g4bwxstsf`" <> _cites,
                 "has no `Why:` paragraph under `#### `lib/rail.ex``" <> _why
               ]
             } =
               errors_on(changeset)

      assert %Round{plan: nil} = Pipeline.read_plan(task)
    end

    test "a plan citing its project's active rules in a Why and a decision is saved", %{
      task: task,
      project: project
    } do
      %Learning{id: active} = learning(project, %{rule: "Kept", kind: :convention})
      %Learning{id: decided} = learning(project, %{rule: "New", kind: :decision})

      plan =
        @plan
        |> String.replace("Why: it is where the change goes.", "Why: as `#{active}` says.")
        |> String.replace("- Decision: one module changes.", "- Decision: one module changes, `#{decided}`.")
        |> String.trim()

      assert {:ok, %Round{plan: ^plan}} = Pipeline.save_plan(task, %{plan: plan})
    end

    test "a plan with data changes, signatures and a sketch is saved, whatever its code blocks hold", %{task: task} do
      plan = """
      ## Implementation plan

      ### Approach

      Extend the module.

      ### Data changes

      - New column `users.slack_notifications`: boolean, off by default,
        existing users included.

      ### Decisions

      - Decision: one module changes.
      - Ruled out: a table.
      - Assumption: it stays small.

      ### Changes

      #### `lib/rail.ex`

      Extends the module.

      Why: it is where the change goes.

      ```elixir
      def go
      ```

      ```elixir sketch
      ### not a section
      #### `not/a/card.ex`
      - not a bullet
      def go, do: :ok
      ```

      #### `lib/rail/old.ex` deleted

      Goes.

      Why: nothing calls it now.

      ### Acceptance criteria

      - 1: `lib/rail.ex`, `lib/rail_test.exs`
      - 3: `lib/rail.ex`

      ### Verification

      - The module goes.
        - and its edge.
      """

      saved = String.trim(plan)
      assert {:ok, %Round{plan: ^saved}} = Pipeline.save_plan(task, %{plan: plan})
    end

    test "a plan says whether its round's demo is recorded", %{task: task} do
      assert {:ok, %Round{record_demo: false}} = Pipeline.save_plan(task, %{plan: @plan})

      assert {:ok, %Round{record_demo: true}} =
               Pipeline.save_plan(task, %{"plan" => @plan, "record_demo" => true})
    end

    test "a second save replaces the first", %{task: task, plan: plan} do
      {:ok, _first} = Pipeline.save_plan(task, %{plan: @plan})
      second = String.replace(plan, "Extend the module.", "Replace the module.")
      {:ok, _second} = Pipeline.save_plan(task, %{plan: second})

      assert %Round{plan: ^second} = Pipeline.read_plan(task)
    end

    test "a plan saved for an option keeps its title after the pick deletes the option", %{
      task: task,
      write_options: write_options
    } do
      write_options.()

      assert {:ok, %{design: %{key: "panel", title: "Usage panel"}}} =
               Pipeline.save_plan(task, %{"plan" => @plan, "design" => "panel"})

      Repo.delete_all(from o in DesignOption, where: o.key == "panel")
      Repo.update_all(from(o in DesignOption, where: o.key == "rows"), set: [picked_at: DateTime.utc_now()])

      assert %Round{design: %{key: "panel", title: "Usage panel"}} = Pipeline.read_plan(task)
    end

    test "a plan saved before the pick with no option names none, and a later save for none clears the option", %{
      task: task,
      write_options: write_options
    } do
      write_options.()

      assert {:ok, %{design: nil}} = Pipeline.save_plan(task, %{plan: @plan})
      assert {:ok, %{design: %{key: "rows"}}} = Pipeline.save_plan(task, %{plan: @plan, design: "rows"})
      assert {:ok, %{design: nil}} = Pipeline.save_plan(task, %{plan: @plan})
      assert %Round{design: nil} = Pipeline.read_plan(task)
    end

    test "a key naming no option, or any key with no options, is refused and leaves the last good save", %{
      task: task,
      plan: plan,
      write_options: write_options
    } do
      assert {:error, no_options} = Pipeline.save_plan(task, %{plan: @plan, design: "rows"})
      assert %{design: ["names an option, but no design options are saved; leave it out"]} = errors_on(no_options)

      write_options.()
      good = String.replace(plan, "Extend the module.", "Good.")
      {:ok, _good} = Pipeline.save_plan(task, %{plan: good, design: "rows"})

      assert {:error, unknown} = Pipeline.save_plan(task, %{plan: @plan, design: "cards"})
      assert %{design: ["cards is not a saved design option; it is one of rows, panel"]} = errors_on(unknown)

      assert %Round{plan: ^good, design: %{key: "rows"}} = Pipeline.read_plan(task)
    end
  end

  test "once the round is approved its plan no longer changes", %{task: task} do
    {:ok, round} = Pipeline.save_plan(task, %{title: "Usage charts", description: "Show usage.", plan: @plan})
    round |> Round.approve_changeset(nil) |> Repo.update!()

    assert {:error, :round_approved} = Pipeline.save_plan(task, %{title: "Something else"})
    assert %Round{ticket: %{title: "Usage charts"}} = Pipeline.read_plan(task)
  end

  describe "a step the task's workflow turned off" do
    setup %{task: task} do
      skipping = fn steps ->
        issue = Repo.preload(task, :issue).issue |> Ecto.Changeset.change(skipped_steps: steps) |> Repo.update!()
        %{task | issue: issue}
      end

      %{skipping: skipping}
    end

    test "with Product off, any part of the ticket is refused and nothing is saved", %{skipping: skipping} do
      task = skipping.([:product])

      assert {:error, {:step_off, :product}} = Pipeline.save_plan(task, %{title: "Usage charts", plan: @plan})
      assert {:error, {:step_off, :product}} = Pipeline.save_plan(task, %{estimate: 2})
      assert Pipeline.read_plan(task) == nil
    end

    test "with Architect off, a plan is refused and the ticket saves as before", %{skipping: skipping} do
      task = skipping.([:architect])

      assert {:error, {:step_off, :architect}} =
               Pipeline.save_plan(task, %{title: "Usage charts", description: "Show usage.", plan: @plan})

      assert {:ok, %Round{plan: nil, ticket: %{title: "Usage charts"}}} =
               Pipeline.save_plan(task, %{title: "Usage charts", description: "Show usage."})
    end

    test "with the demo off, asking for one is refused, and saying no demo is not", %{skipping: skipping} do
      task = skipping.([:demo])

      assert {:error, {:step_off, :demo}} =
               Pipeline.save_plan(task, %{title: "Usage charts", description: "Show usage.", record_demo: true})

      assert {:ok, %Round{record_demo: false}} =
               Pipeline.save_plan(task, %{title: "Usage charts", description: "Show usage.", record_demo: false})
    end
  end

  describe "versions" do
    test "each save that changes the ticket or the plan adds a version of what changed, and one that changes nothing adds none",
         %{task: %Task{id: task_id} = task} do
      plan = String.trim(@plan)
      {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Usage charts", description: "Show usage."})
      {:ok, _same} = Pipeline.save_plan(task, %{title: " Usage charts ", description: "Show usage.\n"})
      {:ok, _plan} = Pipeline.save_plan(task, %{plan: plan})
      {:ok, _same} = Pipeline.save_plan(task, %{plan: plan, title: "Usage charts"})
      {:ok, _estimate} = Pipeline.save_plan(task, %{estimate: 5})

      assert [
               %DocumentVersion{
                 target: :ticket,
                 text: nil,
                 fields: %{
                   "title" => "Usage charts",
                   "description" => "Show usage.",
                   "priority" => "high",
                   "estimate" => 3
                 }
               },
               %DocumentVersion{target: :plan, text: ^plan, fields: nil},
               %DocumentVersion{target: :ticket, fields: %{"title" => "Usage charts", "estimate" => 5}}
             ] =
               Repo.all(
                 from v in DocumentVersion, where: v.task_id == ^task_id, order_by: [asc: v.inserted_at, asc: v.id]
               )
    end

    test "a refused save adds no version", %{task: %Task{id: task_id} = task} do
      {:ok, _ticket} = Pipeline.save_plan(task, %{title: "Usage charts", description: "Show usage."})

      assert {:error, %Ecto.Changeset{}} = Pipeline.save_plan(task, %{plan: "No heading."})
      assert [%DocumentVersion{target: :ticket}] = Repo.all(from v in DocumentVersion, where: v.task_id == ^task_id)
    end
  end
end
