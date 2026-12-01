defmodule Rail.Mcp.Utils.RunToolBrowserConnectTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolBrowserConnect

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.BrowserSession
  alias Rail.Tools.Schemas.OsProcess

  # The Chrome a task's browsers live in is a container in its pod, which `BrowserSessionTest` drives. Here each
  # browser is stubbed at the session: what is under test is which name opens which browser, and which account its
  # tab is signed in as.
  setup %{project: project} do
    # A role's prompt is read from the project's clone, which another test may have made, so reading it here
    # would spawn git: these see no prompt file on the default branch, as when there is no clone.
    stub(Rail.Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)

    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Sign in"})
    {:ok, task} = Pipeline.create_task(issue, :review)
    on_exit(fn -> File.rm_rf(task.scratch_path) end)

    # The browsers open in the task's Chrome, by name: whether each is signed in, as whom, and where its tab is.
    browsers = start_supervised!({Agent, fn -> %{} end})

    stub(Tools, :start_browser_session, fn _task, name, opts ->
      Agent.get_and_update(browsers, fn open ->
        cond do
          Map.has_key?(open, name) -> {{:ok, name}, open}
          opts[:existing] -> {{:error, :no_browser}, open}
          true -> {{:ok, name}, Map.put(open, name, %{signed_in?: false, account: nil, url: nil})}
        end
      end)
    end)

    stub(Tools, :list_browser_sessions, fn _task -> Agent.get(browsers, &Map.keys/1) end)
    stub(Tools, :get_browser_url, fn _task, name -> Agent.get(browsers, &get_in(&1, [name, :url])) end)

    stub(BrowserSession, :details, fn name ->
      browsers |> Agent.get(&Map.fetch!(&1, name)) |> Map.put(:page_url, "ws://127.0.0.1:9222/devtools/page/#{name}")
    end)

    stub(BrowserSession, :sign_in, fn name, link, account ->
      Agent.update(
        browsers,
        &Map.update!(&1, name, fn open -> %{open | signed_in?: true, account: account, url: link} end)
      )
    end)

    # The driver lands in Rail's copy of the scratch folder; the pod's copy is the runner's to write.
    stub(Tools, :put_sandbox_files, fn _task, _files -> :ok end)

    # Stand-ins for a project's seed, run in the agent's own sandbox: `bin/seed` makes the next account each run, logs
    # a link of its own on the way, and prints the magic link last.
    seeded = :counters.new(1, [])

    stub(Tools, :run_in_sandbox, fn
      _os_process, "bin/seed" ->
        :ok = :counters.add(seeded, 1, 1)
        n = :counters.get(seeded, 1)

        {:ok,
         %{
           exit_code: 0,
           output:
             "Created explorer-#{n}@rail.test in Acme #{n}, see http://127.0.0.1:4100/\n" <>
               "Sign in: http://127.0.0.1:4100/signin.html?n=#{n}.\n"
         }}

      _os_process, "bin/broken" ->
        {:ok, %{exit_code: 3, output: "could not reach the database\n"}}

      _os_process, "bin/linkless" ->
        {:ok, %{exit_code: 0, output: "Created someone@rail.test\n"}}

      _os_process, "bin/nameless" ->
        {:ok, %{exit_code: 0, output: "http://127.0.0.1:4100/signin.html\n"}}
    end)

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :qa)

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    os_process =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: task.id,
        stream_path: Path.join(task.scratch_path, "stream.ndjson"),
        status: :running,
        started_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    %{
      task: task,
      project: project,
      opts: [stage: :qa, os_process: os_process],
      link: "http://127.0.0.1:4100/signin.html",
      browsers: browsers,
      seeded: seeded
    }
  end

  # An iOS or Android agent's app runs on a device on the Mac rather than in Chrome.
  test "an iOS agent is sent to its device and opens no browser", %{task: task} do
    reject(Tools, :start_browser_session, 3)

    assert {:refused, said} =
             run_tool_browser_connect(task, %{}, stage: :qa, os_process: %OsProcess{platform: :ios, task_id: task.id})

    assert said =~ "call device_connect"
  end

  test "each name is a browser of its own, signed in once as an account of its own", %{
    task: task,
    project: project,
    opts: opts,
    link: link,
    seeded: seeded
  } do
    project |> Ecto.Changeset.change(account_seed_command: "bin/seed") |> Repo.update!()
    {:ok, task} = Pipeline.get_task(task.id)

    assert {:ok, first} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    assert first =~ "Browser: explorer 1"
    assert first =~ "Your tab: ws://127.0.0.1:9222/devtools/page/explorer 1"
    assert first =~ "Signed in as: explorer-1@rail.test"

    assert {:ok, second} = run_tool_browser_connect(task, %{"browser" => "explorer 2"}, opts)
    assert second =~ "Signed in as: explorer-2@rail.test"

    assert Tools.get_browser_url(task, "explorer 1") == link <> "?n=1"
    assert Tools.get_browser_url(task, "explorer 2") == link <> "?n=2"

    # Connecting again keeps the account it already has rather than making another,
    # and a reconnect asking for bare is told it is still signed in.
    assert {:ok, again} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    assert again =~ "Signed in as: explorer-1@rail.test"
    assert again =~ "Now at: #{link}?n=1"
    refute again =~ "`bare` only opens a new browser"

    assert {:ok, bare} = run_tool_browser_connect(task, %{"browser" => "explorer 1", "account" => "bare"}, opts)
    assert bare =~ "Signed in as: explorer-1@rail.test"
    assert bare =~ "`bare` only opens a new browser, so ask under a new name"

    assert :counters.get(seeded, 1) == 2
  end

  # Two connects for one new name at once are one browser: the second waits for the
  # first to open and sign it in, so the seed runs once.
  test "connects for one new name at once share one browser, one account and one seed run", %{
    task: task,
    project: project,
    opts: opts,
    seeded: seeded
  } do
    project |> Ecto.Changeset.change(account_seed_command: "bin/seed") |> Repo.update!()
    {:ok, task} = Pipeline.get_task(task.id)

    replies =
      1..4
      |> Enum.map(fn _caller -> Task.async(fn -> run_tool_browser_connect(task, %{"browser" => "twin"}, opts) end) end)
      |> Task.await_many(10_000)

    assert [["Your tab: " <> _tab, "Signed in as: explorer-1@rail.test" <> _own]] =
             replies
             |> Enum.map(fn {:ok, reply} ->
               ~r/^(?:Your tab|Signed in as): .*$/m |> Regex.scan(reply) |> List.flatten()
             end)
             |> Enum.uniq()

    assert :counters.get(seeded, 1) == 1
  end

  test "a browser asked for bare opens with nobody signed in and the seed not run", %{
    task: task,
    project: project,
    opts: opts,
    browsers: browsers,
    seeded: seeded
  } do
    project |> Ecto.Changeset.change(account_seed_command: "bin/seed") |> Repo.update!()
    {:ok, task} = Pipeline.get_task(task.id)

    assert {:ok, text} = run_tool_browser_connect(task, %{"browser" => "signup", "account" => "bare"}, opts)

    refute text =~ "Signed in as"
    refute text =~ "Account seed: none"
    assert text =~ "Now at: about:blank"
    assert %{"signup" => %{signed_in?: true, account: nil, url: nil}} = Agent.get(browsers, & &1)

    # Asked for again without `bare`, it stays the bare browser it was opened as.
    assert {:ok, again} = run_tool_browser_connect(task, %{"browser" => "signup"}, opts)
    refute again =~ "Signed in as"
    assert :counters.get(seeded, 1) == 0
  end

  test "with no seed set, a browser opens with nobody signed in and says so", %{
    task: task,
    opts: opts,
    browsers: browsers
  } do
    {:ok, task} = Pipeline.get_task(task.id)
    reject(Tools, :run_in_sandbox, 2)

    assert {:ok, text} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)

    assert text =~ "Browser: explorer 1"
    refute text =~ "Signed in as"
    assert text =~ "Account seed: none, so sign in as your prompt says."
    assert %{"explorer 1" => %{url: nil}} = Agent.get(browsers, & &1)

    # Every connect says so, a reconnect included.
    assert {:ok, again} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    assert again =~ "Account seed: none"
  end

  # The seed is the project's, so what it said is what the agent needs to report it. A tab it never signed in is
  # signed in by the next connect, whether its session is the same one or one found again after a restart.
  test "a seed that fails says so with the end of what it printed, and runs again next time", %{
    task: task,
    project: project,
    opts: opts,
    seeded: seeded
  } do
    project |> Ecto.Changeset.change(account_seed_command: "bin/broken") |> Repo.update!()
    {:ok, task} = Pipeline.get_task(task.id)

    assert {:refused, refused} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    assert refused =~ "The account seed `bin/broken` exited with 3"
    assert refused =~ "could not reach the database"

    project |> Ecto.Changeset.change(account_seed_command: "bin/seed") |> Repo.update!()
    {:ok, task} = Pipeline.get_task(task.id)

    assert {:ok, text} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    assert text =~ "Signed in as: explorer-1@rail.test"
    assert :counters.get(seeded, 1) == 1
  end

  # A task's browsers share its pod's Chrome, so a task's explorers beyond its share wait their turn, and get it as
  # soon as one that has finished is closed.
  test "a browser asked for beyond the task's share waits for one of its others to close", %{
    task: task,
    opts: opts,
    browsers: browsers
  } do
    stub(Rail, :browser_max_per_task, fn -> 1 end)

    {:ok, task} = Pipeline.get_task(task.id)
    assert {:ok, _first} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    # The one already open is handed back whatever else is: only a new browser takes a place.
    assert {:ok, _again} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)

    waiting = Task.async(fn -> run_tool_browser_connect(task, %{"browser" => "explorer 2"}, opts) end)

    refute Task.yield(waiting, 200)
    refute Agent.get(browsers, &Map.has_key?(&1, "explorer 2"))

    :ok = Agent.update(browsers, &Map.delete(&1, "explorer 1"))

    assert {:ok, second} = Task.await(waiting, 5_000)
    assert second =~ "Browser: explorer 2"
  end

  test "a browser nothing made room for is refused, saying why", %{task: task, opts: opts, browsers: browsers} do
    stub(Rail, :browser_max_per_task, fn -> 1 end)
    stub(Rail, :browser_slot_wait_ms, fn -> 0 end)

    {:ok, task} = Pipeline.get_task(task.id)
    assert {:ok, _first} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)

    assert {:refused, said} = run_tool_browser_connect(task, %{"browser" => "explorer 2"}, opts)
    assert said =~ "already has 1 browsers open"
    assert ["explorer 1"] = Agent.get(browsers, &Map.keys/1)
  end

  # Chrome restarted under a running pass. The explorer gets a browser again, and is told it is
  # not the one it had, rather than left to work out why it is looking at a blank page.
  test "a browser Chrome lost is opened again and said to be a new one", %{task: task, opts: opts} do
    {:ok, task} = Pipeline.get_task(task.id)
    assert {:ok, first} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    refute first =~ "Chrome restarted"

    expect(Tools, :start_browser_session, fn _task, "explorer 1", [{:existing, true} | _opts] ->
      {:error, :browser_restarted}
    end)

    assert {:ok, again} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    assert again =~ "Chrome restarted since `explorer 1` was opened, so this is a new tab"

    assert {:ok, later} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    refute later =~ "Chrome restarted"
  end

  test "a browser that cannot be opened is Rail's failure, not the agent's", %{task: task, opts: opts} do
    stub(Tools, :start_browser_session, fn
      _task, "explorer 1", [{:existing, true} | _opts] -> {:error, {:browser_unavailable, :enoent}}
      _task, "explorer 2", [{:existing, true} | _opts] -> {:error, :no_browser}
      _task, "explorer 2", _opts -> {:error, {:browser_unavailable, :enoent}}
    end)

    assert {:error, {:browser_unavailable, :enoent}} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    assert {:error, {:browser_unavailable, :enoent}} = run_tool_browser_connect(task, %{"browser" => "explorer 2"}, opts)

    # Plan cannot design without it, so there it fails the plan too.
    assert {:refused, "Plan's browser could not start ({:browser_unavailable, :enoent})." <> _rest} =
             run_tool_browser_connect(task, %{"browser" => "explorer 1"}, Keyword.put(opts, :stage, :plan))
  end

  test "a seed that prints no link signs nobody in and says what it printed", %{
    task: task,
    project: project,
    opts: opts,
    browsers: browsers
  } do
    project |> Ecto.Changeset.change(account_seed_command: "bin/linkless") |> Repo.update!()
    {:ok, task} = Pipeline.get_task(task.id)

    assert {:refused, refused} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    assert refused =~ "printed no link to sign in with"
    assert refused =~ "Created someone@rail.test"
    assert %{"explorer 1" => %{signed_in?: false}} = Agent.get(browsers, & &1)
  end

  test "a seed that prints a link and no email signs the tab in without naming the account", %{
    task: task,
    project: project,
    opts: opts,
    link: link,
    browsers: browsers
  } do
    project |> Ecto.Changeset.change(account_seed_command: "bin/nameless") |> Repo.update!()
    {:ok, task} = Pipeline.get_task(task.id)

    assert {:ok, text} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    refute text =~ "Signed in as"
    refute text =~ "Account seed: none"
    assert %{"explorer 1" => %{signed_in?: true, account: nil, url: ^link}} = Agent.get(browsers, & &1)
  end

  test "a seed that runs too long, or cannot be run, is said", %{task: task, project: project, opts: opts} do
    project |> Ecto.Changeset.change(account_seed_command: "bin/seed") |> Repo.update!()
    {:ok, task} = Pipeline.get_task(task.id)

    expect(Tools, :run_in_sandbox, fn _os_process, "bin/seed" -> {:error, :timeout} end)

    assert {:refused, "The account seed `bin/seed` did not finish within two minutes" <> _rest} =
             run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)

    expect(Tools, :run_in_sandbox, fn _os_process, _seed -> {:error, :not_running} end)
    assert {:error, :not_running} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
  end

  test "an account or a name Rail cannot use is refused before anything opens", %{task: task, opts: opts} do
    reject(Tools, :start_browser_session, 3)

    assert {:refused, "`account` is `fresh` or `bare`." <> _rest} =
             run_tool_browser_connect(task, %{"browser" => "explorer 1", "account" => "admin"}, opts)

    assert {:refused, "`browser` is a name" <> _rest} = run_tool_browser_connect(task, %{"browser" => ""}, opts)
  end

  # Plan starts while its checkout is set up beside it, and until then there is no app to sign in to.
  test "Plan is told to carry on without a browser while its checkout is still being set up", %{
    task: task,
    project: project,
    opts: opts
  } do
    task = %{task | project: %{project | setup_script: "bin/setup"}, setup_finished_at: nil}
    plan = Keyword.put(opts, :stage, :plan)
    reject(Tools, :start_browser_session, 3)

    setup_process =
      Repo.insert!(%OsProcess{
        run_id: opts[:os_process].run_id,
        task_id: task.id,
        kind: :setup,
        stream_path: Path.join(task.scratch_path, "setup.log"),
        status: :running,
        started_at: DateTime.utc_now()
      })

    assert {:refused, "The checkout's setup script is still running" <> _rest} =
             run_tool_browser_connect(task, %{}, plan)

    setup_process |> OsProcess.changeset(%{status: :finished}) |> Repo.update!()

    assert {:refused, "The checkout's setup script did not finish" <> refused} =
             run_tool_browser_connect(task, %{}, plan)

    assert refused =~ "never from the code alone, so the plan failed"
    assert refused =~ "Save no design option."

    assert %Run{error: "The checkout's setup script did not finish" <> _rest} =
             Repo.get!(Run, opts[:os_process].run_id)
  end

  # Plan draws its options from the app, so a browser it cannot sign in is the plan failing, not a thing to work around.
  test "a browser that cannot start at Plan fails the plan, while elsewhere it is only said", %{
    task: task,
    project: project,
    opts: opts
  } do
    project |> Ecto.Changeset.change(account_seed_command: "bin/broken") |> Repo.update!()
    {:ok, task} = Pipeline.get_task(task.id)

    assert {:refused, "The account seed" <> _rest} = run_tool_browser_connect(task, %{"browser" => "explorer 1"}, opts)
    assert %Run{error: nil} = Repo.get!(Run, opts[:os_process].run_id)

    assert {:refused, "Plan's browser could not start: The account seed `bin/broken` exited with 3" <> rest} =
             run_tool_browser_connect(task, %{"browser" => "explorer 2"}, Keyword.put(opts, :stage, :plan))

    assert rest =~ "Save no design option."

    assert %Run{error: "Plan's browser could not start: The account seed" <> _rest} =
             Repo.get!(Run, opts[:os_process].run_id)
  end
end
