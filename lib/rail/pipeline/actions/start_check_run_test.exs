defmodule Rail.Pipeline.Actions.StartCheckRunTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Git
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Round
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Screen
  alias Rail.Pipeline.Workers.DeleteObjects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    task = learnings_task(project, "SCR-1", :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    worktree = Path.join(task.scratch_path, "worktree")
    Enum.each([worktree, worktree <> ".git"], &File.mkdir_p!/1)
    {:ok, task} = Pipeline.update_task(task, %{checkout_path: worktree})

    stub(Git, :branch_fingerprint, fn %{checkout_path: ^worktree} ->
      %{head_sha: String.duplicate("a", 40), dirty_digest: String.duplicate("0", 64)}
    end)

    runs =
      Map.new([:qa, :review, :demo], fn stage ->
        {:ok, role} = Roles.get_role(project_id: project.id, stage: stage)
        {:ok, run} = Pipeline.start_or_resume_run(task, role, worktree, fresh: true)
        {stage, %{run | role: role}}
      end)

    %{task: task, runs: runs, worktree: worktree, base: String.duplicate("b", 40)}
  end

  test "QA is spawned fresh on its own model, told to drive its own browser and save a report", %{
    task: task,
    runs: runs
  } do
    {:ok, _saved} = Pipeline.save_report(task, :engineer, "Guarded the nil in the action.")

    expect(Tools, :start_os_process, fn %Run{} = spawned, ["-p", prompt, "--model", "claude-opus-5-5" | _rest] = argv ->
      refute "--resume" in argv
      refute "--agents" in argv
      assert prompt =~ "You are QA for the change below"
      assert prompt =~ "yours is named `qa`"
      assert prompt =~ "Save your report with `save_report` before you end your turn."
      assert prompt =~ "<report from=\"engineer\">\nGuarded the nil in the action.\n</report>"
      assert prompt =~ "There is no approved plan for this round, so the ticket below is the whole specification."
      assert prompt =~ "Keep the screen states current"
      assert prompt =~ "When the change reaches iOS or Android"
      assert prompt =~ "call `mac_connect` to borrow the Mac"
      assert prompt =~ "ssh -F /tmp/rail-mac/config mac -f -N -R PORT:127.0.0.1:PORT"
      assert prompt =~ "run `adb reverse tcp:PORT tcp:PORT` on the Mac before you open the app there"
      assert prompt =~ "Call `mac_release` once you are done"
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(runs.qa)
    refute File.exists?(Path.join([task.scratch_path, "qa", "evidence"]))
  end

  test "QA and the demo on iOS or Android drive their device, and each platform's QA report is labelled", %{
    task: task,
    project: project,
    worktree: worktree
  } do
    {:ok, _saved} = Pipeline.save_report(task, :qa, "The web page saves.")
    {:ok, _saved} = Pipeline.save_report(task, :qa, "The iPhone app saves.", :ios)
    {:ok, _saved} = Pipeline.save_report(task, :qa, "The Android app saves.", :android)

    {:ok, qa} = Roles.get_role(project_id: project.id, stage: :qa)
    {:ok, demo} = Roles.get_role(project_id: project.id, stage: :demo)
    {:ok, ios} = Pipeline.start_or_resume_run(task, qa, worktree, fresh: true, platform: :ios)
    {:ok, android} = Pipeline.start_or_resume_run(task, demo, worktree, fresh: true, platform: :android)

    expect(Tools, :start_os_process, 2, fn %Run{platform: platform} = spawned, ["-p", prompt | _rest] ->
      case platform do
        :ios ->
          assert prompt =~ "You check the iOS app; other agents check the change's other platforms."
          assert prompt =~ "Then call `mac_connect`, which lends you the Mac"
          assert prompt =~ "the `.app` bundle you built, on the Mac: Rail boots the iOS simulator"

          assert prompt =~
                   "Drive taps and flows with Maestro on the Mac, `ssh -F /tmp/rail-mac/config mac 'maestro test <flow>.yaml'`"

          refute prompt =~ "drive the app in your browser"

        :android ->
          assert prompt =~ "the `.apk` you built, on the Mac: Rail boots the Android emulator"
      end

      assert prompt =~ "<report from=\"qa\">\nThe web page saves.\n</report>"
      assert prompt =~ ~s(The report QA on iOS saved this round:\n\n<report from="qa" platform="ios">)
      assert prompt =~ ~s(The report QA on Android saved this round:\n\n<report from="qa" platform="android">)
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(%{ios | role: qa})
    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(%{android | role: demo})
    assert %Run{platform: :ios} = ios
  end

  test "the code reviewer reads the branch against the round's approved plan, and drives no browser", %{
    task: task,
    runs: runs
  } do
    Repo.insert!(%Round{task_id: task.id, number: 1, plan: "Filter by vendor.", approved_at: DateTime.utc_now()})

    expect(Tools, :start_os_process, fn %Run{} = spawned, ["-p", prompt | _rest] ->
      assert prompt =~ "You are the code reviewer for the change below"
      assert prompt =~ "This is round 1. Read the change with `git diff origin/main...HEAD`."
      assert prompt =~ "Filter by vendor."
      refute prompt =~ "browser_connect"
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(runs.review)
  end

  test "QA re-checks a later round's own change, not every acceptance criterion", %{
    task: task,
    runs: runs,
    worktree: worktree,
    base: base
  } do
    stub(Git, :commits_since, fn %{checkout_path: ^worktree}, ^base -> {:ok, %{merges: false}} end)
    Repo.insert!(%Round{task_id: task.id, number: 1, plan: "Filter by vendor.", approved_at: DateTime.utc_now()})

    Repo.insert!(%Round{
      task_id: task.id,
      number: 2,
      plan: "Guard the nil.",
      base_head: base,
      approved_at: DateTime.utc_now()
    })

    expect(Tools, :start_os_process, fn %Run{} = spawned, ["-p", prompt | _rest] ->
      assert prompt =~ "This is round 2: the first round checked every acceptance criterion"
      assert prompt =~ "in one line for each area of criteria left out, why the round's change cannot reach it"
      assert prompt =~ "checks for what the round's diff touches"

      assert prompt =~
               "Read the whole change with `git diff origin/main...HEAD`, and this round's own change with `git diff #{base}..HEAD`."

      refute prompt =~ "every acceptance criterion gets at least one check"
      refute prompt =~ "This round merged the default branch in"
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(runs.qa)
  end

  test "a round that merged the default branch points its checkers at what the merge changed in the branch's files",
       %{task: task, runs: runs, worktree: worktree, base: base} do
    stub(Git, :commits_since, fn %{checkout_path: ^worktree}, ^base -> {:ok, %{merges: true}} end)

    Repo.insert!(%Round{
      task_id: task.id,
      number: 2,
      plan: "Merge it in.",
      base_head: base,
      approved_at: DateTime.utc_now()
    })

    expect(Tools, :start_os_process, fn %Run{} = spawned, ["-p", prompt | _rest] ->
      assert prompt =~ "You are the code reviewer for the change below"
      assert prompt =~ "the whole change, and this round's own change when one is named below"

      assert prompt =~
               "This round merged the default branch in, so most of its own change is work the default branch already holds: what the merge changed in the files the branch had touched before it is `git diff #{base}..HEAD -- $(git diff --name-only origin/main...#{base})`."

      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(runs.review)

    expect(Tools, :start_os_process, fn %Run{} = spawned, ["-p", prompt | _rest] ->
      assert prompt =~ "checks for what the merge changed in the files the branch had touched"
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(runs.qa)
  end

  test "QA walks every acceptance criterion again when the round's start is no longer in the branch", %{
    task: task,
    runs: runs,
    worktree: worktree,
    base: base
  } do
    stub(Git, :commits_since, fn %{checkout_path: ^worktree}, ^base -> {:error, :not_ancestor} end)

    Repo.insert!(%Round{
      task_id: task.id,
      number: 2,
      plan: "Guard the nil.",
      base_head: base,
      approved_at: DateTime.utc_now()
    })

    expect(Tools, :start_os_process, fn %Run{} = spawned, ["-p", prompt | _rest] ->
      assert prompt =~ "every acceptance criterion gets at least one check quoting it in `criterion`"
      assert prompt =~ "This is round 2. Read the change with `git diff origin/main...HEAD`."
      refute prompt =~ "this round's own change with"
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(runs.qa)
  end

  test "QA shoots every state first, then only those a commit since each one's picture can alter", %{
    task: task,
    runs: runs
  } do
    expect(Tools, :start_os_process, fn %Run{} = spawned, ["-p", prompt | _rest] ->
      assert prompt =~ "No state has been shot yet: shoot every state the change affects."
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(runs.qa)

    Req.Test.expect(Rail.Storage.Clients.ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

    {:ok, %{commit: commit}} =
      Pipeline.save_screen(task, %{key: "file-list", label: "File list", file: "screens/file-list/1.jpg", picture: "jpeg"})

    expect(Tools, :start_os_process, fn %Run{} = spawned, ["-p", prompt | _rest] ->
      assert prompt =~ "Read what changed since with `git diff <commit> HEAD`"
      assert prompt =~ "Carry a state nothing has touched forward with `carry_screen`, as it is"
      assert prompt =~ "`file-list` (File list) on #{String.slice(commit, 0, 7)}."

      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(runs.qa)
  end

  test "QA's start deletes the states of rounds older than the newest earlier one, and keeps this round's", %{
    task: task,
    runs: runs
  } do
    Repo.insert!(%Round{task_id: task.id, number: 1})
    Repo.insert!(%Round{task_id: task.id, number: 2})
    Repo.insert!(%Round{task_id: task.id, number: 3})

    for {key, round} <- [{"dropped", 1}, {"kept", 2}, {"current", 3}] do
      Repo.insert!(%Screen{
        task_id: task.id,
        key: key,
        label: key,
        file: "screens/#{key}/1.jpg",
        taken_at: DateTime.utc_now(),
        round: round
      })
    end

    stub(Tools, :start_os_process, fn %Run{} = spawned, _argv -> {:ok, %OsProcess{run: spawned}} end)

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(runs.qa)
    assert [%Screen{key: "current"}, %Screen{key: "kept"}] = Pipeline.list_screens(task, all_rounds: true)
    assert_enqueued(worker: DeleteObjects, args: %{prefixes: ["tasks/#{task.id}/qa/screens/dropped/1.jpg"]})

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(runs.qa)
    assert [%Oban.Job{}] = all_enqueued(worker: DeleteObjects)
  end

  test "the demo recorder films one walkthrough in its own browser and saves it", %{runs: runs} do
    expect(Tools, :start_os_process, fn %Run{} = spawned, ["-p", prompt | _rest] ->
      assert prompt =~ "You record the demo of the change below"
      assert prompt =~ "yours is named `demo`"
      assert prompt =~ "Call `save_demo` straight after the last beat"
      {:ok, %OsProcess{run: spawned}}
    end)

    assert {:ok, %OsProcess{}} = Pipeline.start_check_run(runs.demo)
  end
end
