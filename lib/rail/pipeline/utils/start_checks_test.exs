defmodule Rail.Pipeline.Utils.StartChecksTest do
  use Rail.DataCase, async: true

  import Rail.Pipeline.Utils.StartChecks

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    task = learnings_task(project, "SCK-1", :review)
    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: worktree, platforms: [:web, :android]})
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    Repo.insert!(%Round{task_id: task.id, number: 1, plan: "Filter.", record_demo: true, approved_at: DateTime.utc_now()})
    stub(Git, :get_or_create_checkout, fn _project, task -> {:ok, task.checkout_path} end)
    stub(Git, :branch_fingerprint, fn _task -> %{head_sha: String.duplicate("a", 40), dirty_digest: "clean"} end)
    test_pid = self()

    stub(Tools, :start_os_process, fn %Run{} = spawned, _argv ->
      spawned = Repo.preload(spawned, :role, force: true)
      send(test_pid, {:started, spawned.role.stage, spawned.platform})
      {:ok, %OsProcess{run: spawned}}
    end)

    %{task: task}
  end

  test "QA and the demo start once for each platform the task spans, and the code reviewer once", %{task: task} do
    {:ok, _saved} = Pipeline.save_report(task, :qa, "Last round, on Android.", :android)
    {:ok, _saved} = Pipeline.save_report(task, :engineer, "Filtered the list.")

    assert :ok = start_checks(task)

    assert_received {:started, :qa, nil}
    assert_received {:started, :qa, :android}
    assert_received {:started, :review, nil}
    assert_received {:started, :demo, nil}
    assert_received {:started, :demo, :android}
    assert [engineer: "Filtered the list."] = Pipeline.read_reports(task)
  end
end
