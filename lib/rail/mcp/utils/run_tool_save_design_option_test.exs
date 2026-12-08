defmodule Rail.Mcp.Utils.RunToolSaveDesignOptionTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolSaveDesignOption

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Tools
  alias Rail.Tools.Schemas.BrowserSession

  setup %{project: project} do
    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Run Tool Design"})

    {:ok, task} = Pipeline.create_task(issue, :plan)
    stub_bucket()
    stub(Tools, :get_sandbox_file, fn _task, path -> {:ok, "<html>#{Path.basename(path)}</html>"} end)

    %{task: task}
  end

  test "a good save is receipted by its key and title, taking only the declared fields", %{task: task} do
    option = %{"key" => "round-bar", "title" => "Round bar", "summary" => "A bar.", "html" => "<script>"}

    assert {:ok, "Saved option round-bar: Round bar. " <> _rest} = run_tool_save_design_option(task, option, [])
    assert %{options: [%{key: "round-bar", title: "Round bar"}]} = Pipeline.read_design(task)
    assert {:ok, "<html>round-bar.html</html>"} = Pipeline.get_design_page(task, "round-bar")
  end

  test "a refusal is passed back as the changeset", %{task: task} do
    assert {:error, %Ecto.Changeset{valid?: false}} = run_tool_save_design_option(task, %{"key" => "round-bar"}, [])
  end

  test "a task whose workflow turned Design off refuses the option, saying Design is off", %{task: task} do
    issue = Repo.preload(task, :issue).issue |> Ecto.Changeset.change(skipped_steps: [:design]) |> Repo.update!()
    option = %{"key" => "round-bar", "title" => "Round bar", "summary" => "A bar."}

    assert {:refused, "Nothing saved: Design is off for this task, so it has no design options."} =
             run_tool_save_design_option(%{task | issue: issue}, option, [])

    assert Pipeline.read_design(task) == nil
  end

  test "at Plan an option is refused until a browser of the task's has opened on the app", %{task: task} do
    option = %{"key" => "round-bar", "title" => "Round bar", "summary" => "A bar."}

    assert {:refused, "Nothing saved: no browser has opened on the running app" <> _rest} =
             run_tool_save_design_option(task, option, stage: :plan)

    Repo.insert!(%BrowserSession{task_id: task.id, name: "plan", status: :finished, started_at: DateTime.utc_now()})

    assert {:refused, "Nothing saved: no browser" <> _rest} = run_tool_save_design_option(task, option, stage: :plan)
    assert Pipeline.read_design(task) == nil

    assert {:ok, "Saved option round-bar" <> _rest} =
             run_tool_save_design_option(task, option, stage: :review_lead)

    Repo.insert!(%BrowserSession{
      task_id: task.id,
      name: "plan",
      status: :finished,
      started_at: DateTime.utc_now(),
      signed_in_at: DateTime.utc_now()
    })

    assert {:ok, "Saved option round-bar" <> _rest} = run_tool_save_design_option(task, option, stage: :plan)
  end
end
