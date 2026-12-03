defmodule Rail.Pipeline.Actions.SaveDesignOptionTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Repo
  alias Rail.Tools

  setup %{project: project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Save Design Option"})
    {:ok, task} = Pipeline.create_task(issue, :plan)
    dir = Path.join(task.scratch_path, "design")
    bucket = stub_bucket()

    stub(Tools, :get_sandbox_file, fn _task, path ->
      case Path.basename(path) do
        "missing" <> _ext -> {:error, :missing}
        file -> {:ok, "<html>#{file}</html>"}
      end
    end)

    Phoenix.PubSub.subscribe(Rail.PubSub, "outputs:#{task.id}")

    %{
      task: task,
      dir: dir,
      bucket: bucket,
      option: %{"key" => "round-bar", "title" => "Round bar above the diff", "summary" => "A bar."}
    }
  end

  test "an option with its page and screenshot is kept with both in the bucket and broadcast", %{
    task: %{id: task_id} = task,
    bucket: bucket,
    option: option
  } do
    assert {:ok, %{key: "round-bar", title: "Round bar above the diff", good_at: [], html_version: version}} =
             Pipeline.save_design_option(task, option)

    assert version =~ ~r/\A[\w-]{16}\z/
    assert %{options: [%{key: "round-bar"}], picked: nil} = Pipeline.read_design(task)
    assert_received {:output_saved, ^task_id}

    assert bucket_objects(bucket) == %{
             "tasks/#{task_id}/design/round-bar.html" => {"text/html", "<html>round-bar.html</html>"},
             "tasks/#{task_id}/design/round-bar.png" => {"image/png", "<html>round-bar.png</html>"}
           }
  end

  test "the page and screenshot are read from the task's sandbox", %{task: %{id: task_id} = task, dir: dir} do
    html = Path.join(dir, "sandboxed.html")
    png = Path.join(dir, "sandboxed.png")

    expect(Tools, :get_sandbox_file, 2, fn
      %{id: ^task_id}, ^html -> {:ok, "<main>new</main>"}
      %{id: ^task_id}, ^png -> {:ok, "png"}
    end)

    assert {:ok, %{key: "sandboxed"}} =
             Pipeline.save_design_option(task, %{"key" => "sandboxed", "title" => "Sandboxed", "summary" => "S."})

    assert {:ok, "<main>new</main>"} = Pipeline.get_design_file(task, "sandboxed", :page)
    assert {:ok, "png"} = Pipeline.get_design_file(task, "sandboxed", :screenshot)
  end

  test "an option saved after the plan was sent takes it back from the tech leads and tells Overview", %{
    task: %{id: task_id} = task,
    option: option
  } do
    Repo.insert!(%Round{task_id: task_id, number: 1, plan: "A plan.", ready_at: DateTime.utc_now()})
    Phoenix.PubSub.subscribe(Rail.PubSub, "pipeline")

    assert {:ok, %{key: "round-bar"}} = Pipeline.save_design_option(task, option)

    assert %Round{ready_at: nil, ready_by_id: nil} = Pipeline.read_plan(task)
    assert_received {:pipeline_changed, ^task_id}
  end

  test "an option saved on an approved plan leaves its send as it was", %{task: %{id: task_id} = task, option: option} do
    sent_at = ~U[2026-01-01 10:00:00.000000Z]
    Repo.insert!(%Round{task_id: task_id, number: 1, plan: "A plan.", ready_at: sent_at, approved_at: sent_at})

    assert {:ok, %{key: "round-bar"}} = Pipeline.save_design_option(task, option)

    assert %Round{ready_at: ^sent_at} = Pipeline.read_plan(task)
  end

  test "an option without its page or screenshot is refused naming each, keeping nothing", %{
    task: task,
    bucket: bucket,
    option: option
  } do
    assert {:error, changeset} = Pipeline.save_design_option(task, %{option | "key" => "missing"})
    assert %{page: [page], screenshot: [screenshot]} = errors_on(changeset)
    assert page =~ "missing.html does not exist yet"
    assert screenshot =~ "missing.png does not exist yet"
    assert Pipeline.read_design(task) == nil
    assert bucket_objects(bucket) == %{}
  end

  test "a bad key or a blank title is refused", %{task: task, option: option} do
    assert {:error, changeset} = Pipeline.save_design_option(task, %{option | "key" => "Round Bar", "title" => " "})
    assert %{key: ["must be lowercase letters, digits and dashes"], title: ["can't be blank"]} = errors_on(changeset)
  end

  test "saving a key again updates it in place", %{task: task, option: option} do
    {:ok, _first} = Pipeline.save_design_option(task, option)
    {:ok, _inline} = Pipeline.save_design_option(task, %{option | "key" => "inline", "title" => "Inline"})

    assert {:ok, %{title: "Renamed", costs: ["44px"], assumptions: ""}} =
             Pipeline.save_design_option(
               task,
               Map.merge(option, %{"title" => "Renamed", "costs" => ["44px", " "], "assumptions" => nil})
             )

    assert %{options: [%{key: "round-bar", title: "Renamed"}, %{key: "inline"}]} = Pipeline.read_design(task)
  end

  test "a fourth key before a pick is added after the first three, which stay as they were", %{
    task: task,
    option: option
  } do
    for key <- ["round-bar", "inline", "drawer"],
        do: {:ok, _saved} = Pipeline.save_design_option(task, %{option | "key" => key, "title" => "Title #{key}"})

    assert {:ok, %{key: "fourth", title: "Round bar with inline drafts"}} =
             Pipeline.save_design_option(task, %{option | "key" => "fourth", "title" => "Round bar with inline drafts"})

    assert %{
             options: [
               %{key: "round-bar", title: "Title round-bar"},
               %{key: "inline", title: "Title inline"},
               %{key: "drawer", title: "Title drawer"},
               %{key: "fourth", title: "Round bar with inline drafts"}
             ],
             picked: nil
           } = Pipeline.read_design(task)
  end

  test "after a pick every other key is refused, a new one too, and the picked one can be saved", %{
    task: task,
    option: option
  } do
    put_design(task, [%{key: "round-bar", title: "Round bar"}, %{key: "fourth", title: "Fourth"}], picked: "fourth")

    for key <- ["round-bar", "fifth"] do
      assert {:error, changeset} = Pipeline.save_design_option(task, %{option | "key" => key})
      assert %{key: ["is not the picked option fourth, the only one that can be saved now"]} = errors_on(changeset)
    end

    assert {:ok, %{key: "fourth", summary: "Refined."}} =
             Pipeline.save_design_option(task, %{option | "key" => "fourth", "summary" => "Refined."})

    assert %{picked: "fourth"} = Pipeline.read_design(task)
  end

  test "an option on a task whose workflow turned Design off is refused", %{task: task, option: option} do
    Repo.preload(task, :issue).issue |> Ecto.Changeset.change(skipped_steps: [:design]) |> Repo.update!()

    assert {:error, {:step_off, :design}} = Pipeline.save_design_option(Repo.reload!(task), option)
  end
end
