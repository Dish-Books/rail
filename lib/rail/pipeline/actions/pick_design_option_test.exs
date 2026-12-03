defmodule Rail.Pipeline.Actions.PickDesignOptionTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Git
  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.DesignOption
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Workers.DeleteObjects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    stub(Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    stub(Git, :get_or_create_checkout, fn _project, task -> {:ok, task.checkout_path} end)

    scope = system_scope()

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :plan)

    {:ok, issue} = Issues.create_issue(scope, project, %{title: "Issue", description: "Pick Design"})
    {:ok, task} = Pipeline.create_task(issue, :plan)
    checkout_path = Path.join(System.tmp_dir!(), "rail_pkd_wt_#{System.unique_integer([:positive])}")
    Enum.each([checkout_path, checkout_path <> ".git"], &File.mkdir_p!/1)
    on_exit(fn -> File.rm_rf(checkout_path) end)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: checkout_path})

    table = %{
      key: "table",
      title: "Table",
      summary: "Dense rows.",
      good_at: ["Many per screen"],
      costs: ["Hard to scan"],
      assumptions: "Fifty per page."
    }

    put_design(task, [%{key: "cards", title: "Cards"}, table, %{key: "timeline", title: "Timeline"}])

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        stage_outcome: :done,
        conversation_id: "sess_pick_design",
        started_at: DateTime.utc_now()
      })

    %{task: task, role: role, run: run, design: Pipeline.read_design(task)}
  end

  test "a pick at Plan records the pick, deletes the others and says only what was picked", %{
    task: %{id: task_id} = task,
    run: run
  } do
    stub(Tools, :start_os_process, fn spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")

    assert {:ok, %Run{}} = Pipeline.pick_design_option(system_scope(), run, "table")

    assert_received {:output_saved, ^task_id}

    assert %{
             picked: "table",
             picked_at: %DateTime{},
             options: [
               %{
                 key: "table",
                 title: "Table",
                 summary: "Dense rows.",
                 good_at: ["Many per screen"],
                 costs: ["Hard to scan"],
                 assumptions: "Fifty per page."
               }
             ]
           } = Pipeline.read_design(task)

    assert ["[human] I picked Table (table)." | _rest] = Enum.map(Pipeline.list_run_events(run), & &1.line)

    assert_enqueued(
      worker: DeleteObjects,
      args: %{
        prefixes:
          for(
            key <- ["cards", "timeline"],
            file <- ["#{key}.html", "#{key}.png"],
            do: "tasks/#{task_id}/design/#{file}"
          )
      }
    )
  end

  test "a design that already has a pick is not picked again", %{task: task, run: run} do
    Repo.delete_all(DesignOption)
    put_design(task, [%{key: "cards", title: "Cards"}, %{key: "table", title: "Table"}], picked: "cards")
    design = Pipeline.read_design(task)

    assert {:error, :already_picked} = Pipeline.pick_design_option(system_scope(), run, "table")

    assert Pipeline.read_design(task) == design
    refute_enqueued(worker: DeleteObjects)
  end

  test "only an option the designer saved can be picked", %{task: task, run: run, design: design} do
    assert {:error, :option_not_found} = Pipeline.pick_design_option(system_scope(), run, "grid")
    assert Pipeline.read_design(task) == design
  end

  test "nothing is picked before the designer saves its options", %{task: task, run: run} do
    Repo.delete_all(DesignOption)

    assert {:error, :design_not_found} = Pipeline.pick_design_option(system_scope(), run, "cards")
    assert Pipeline.read_design(task) == nil
  end

  test "a pick while Plan is working is recorded without a message, for the next one sent to carry", %{
    task: %{id: task_id} = task,
    run: run
  } do
    {:ok, working} = Pipeline.update_run(run, %{status: :running})
    reject(&Tools.start_os_process/2)
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")

    assert {:ok, %Run{status: :running, pending_chat: nil}} =
             Pipeline.pick_design_option(system_scope(), working, "cards")

    assert_received {:output_saved, ^task_id}
    assert %{picked: "cards", options: [%{key: "cards"}]} = Pipeline.read_design(task)
  end

  test "a task at Engineer has nothing left to pick", %{task: %{id: task_id} = task, run: run, design: design} do
    {:ok, _moved} = Pipeline.update_task(task, %{stage: :engineer})
    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task_id}")

    assert {:error, {:invalid_stage, :engineer}} = Pipeline.pick_design_option(system_scope(), run, "cards")

    refute_received {:output_saved, ^task_id}
    assert Pipeline.read_design(task) == design
  end

  test "a pick the designer cannot hear about is not recorded", %{task: task, role: role, design: design} do
    {:ok, silent} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :finished,
        started_at: DateTime.utc_now()
      })

    assert {:error, :chat_unavailable} = Pipeline.pick_design_option(system_scope(), silent, "cards")
    assert Pipeline.read_design(task) == design
  end
end
