defmodule Rail.Tools.Actions.StartOsProcessTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  import Rail.Tools.Utils.AdmitSandboxes

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.FollowerSupervisor
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Workers.StartAfterUsageReset

  # A signed-in account offering `models`, with its usage windows as a probe stores them,
  # each `{label, percent left, resets_at}`; `attrs` may label it, repoint it or sign it out.
  setup do
    # A role's prompt is read from the project's clone, which another test may have made, so reading it here
    # would spawn git: these see no prompt file on the default branch, as when there is no clone.
    stub(Rail.Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)
    # An engineer turn that ends asks git whether it left uncommitted work; the checkout here is a plain directory.
    stub(Rail.Git, :checkout_dirty?, fn _checkout_path -> false end)

    ready_backend = fn models, windows, attrs ->
      {:ok, backend} =
        Tools.create_backend(
          system_scope(),
          Map.merge(
            %{name: :claude, executable_path: "/usr/bin/true", models: Enum.map(List.wrap(models), &%{id: &1})},
            Map.take(attrs, [:label, :executable_path])
          )
        )

      usage =
        for {label, left, at} <- windows,
            do: %{
              name: label,
              details: %{
                "windows" => [%{"label" => label, "remaining_percent" => left, "resets_at" => DateTime.to_iso8601(at)}]
              }
            }

      backend
      |> Backend.usage_changeset(%{name: :claude, status: Map.get(attrs, :status, :ready), usage: usage})
      |> Repo.update!()
    end

    %{ready_backend: ready_backend}
  end

  setup %{ready_backend: ready_backend, project: project} do
    scope = system_scope()
    unique = System.unique_integer([:positive])

    tmp_dir = Path.join(System.tmp_dir!(), "start_run_test_#{unique}")
    checkout_path = Path.join(tmp_dir, "checkout")
    scratch_path = Path.join(tmp_dir, "scratch")
    File.mkdir_p!(checkout_path)
    File.mkdir_p!(scratch_path)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    # The executable is whatever the account the turn is placed on points at, and only this one offers the role's
    # model. It runs in the task's pod, which here is the suite's pretend one, so nothing runs it.
    model = "claude-start-#{unique}"
    backend = ready_backend.(model, [], %{executable_path: "/bin/sleep"})

    {:ok, seeded_role} = Roles.get_role(project_id: project.id, stage: :engineer)
    {:ok, role} = Roles.update_role(scope, seeded_role, %{model: model})

    issue =
      %Issue{}
      |> Issue.changeset(%{
        project_id: project.id,
        identifier: "SR#{unique}-1",
        title: "Start Run Issue",
        state: :todo
      })
      |> Repo.insert!()

    {:ok, task} =
      %Task{id: UXID.generate!(prefix: "tsk")}
      |> Task.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          branch_name: "start-run-#{unique}",
          checkout_path: checkout_path,
          scratch_path: scratch_path
        },
        project.id
      )
      |> Repo.insert()

    {:ok, run} =
      Pipeline.create_run(%{
        task_id: task.id,
        role_id: role.id,
        status: :starting,
        started_at: DateTime.utc_now()
      })

    %{
      backend: backend,
      model: model,
      role: role,
      run: run,
      scratch_path: scratch_path,
      scope: scope,
      checkout_path: checkout_path
    }
  end

  test "starts the turn in its task's sandbox, and records its row running", %{
    run: %{id: run_id, task_id: task_id} = run
  } do
    assert {:ok, %OsProcess{status: :running, sandbox_id: "sbx_" <> _id, run_id: ^run_id, task_id: ^task_id}} =
             Tools.start_os_process(run, ["2"])
  end

  test "a QA turn is for its run's platform, web's when it names none, and every other turn for the engineer's", %{
    run: run,
    scope: scope
  } do
    {:ok, qa} = Roles.get_role(project_id: Repo.preload(run, :task).task.project_id, stage: :qa)
    {:ok, qa} = Roles.update_role(scope, qa, %{model: Repo.preload(run, :role).role.model})

    for {platform, expected} <- [{:ios, :ios}, {nil, :web}] do
      {:ok, qa_run} =
        Pipeline.create_run(%{
          task_id: run.task_id,
          role_id: qa.id,
          platform: platform,
          status: :starting,
          started_at: DateTime.utc_now()
        })

      assert {:ok, %OsProcess{platform: ^expected}} = Tools.start_os_process(qa_run, ["2"])
    end

    assert {:ok, %OsProcess{platform: :web}} = Tools.start_os_process(run, ["2"])
  end

  # Every turn is pointed at Rail and given a token for it, whatever its role is
  # allowed: what it may actually call is decided on Rail's side, per call.
  # Deciding it twice is how a QA turn ended up told to connect with no token and
  # got a 401 on its first call.
  test "gives every turn a run token in its environment, and records only its hash", %{run: run} do
    assert {:ok, %OsProcess{id: os_process_id}} = Tools.start_os_process(run, ["2"])
    %OsProcess{launch: launch, mcp_token_hash: hash} = Repo.get!(OsProcess, os_process_id)
    assert %{"env" => %{"RAIL_MCP_TOKEN" => token}} = Jason.decode!(launch)
    assert hash == :crypto.hash(:sha256, token)
  end

  # A token is good only while its turn is, so the next turn cannot be driven
  # with the last one's.
  test "a second turn gets a token of its own", %{run: run} do
    {:ok, again} =
      Pipeline.create_run(%{
        task_id: run.task_id,
        role_id: run.role_id,
        status: :starting,
        started_at: DateTime.utc_now()
      })

    {:ok, %OsProcess{} = first} = Tools.start_os_process(run, ["2"])
    {:ok, %OsProcess{} = second} = Tools.start_os_process(again, ["2"])

    tokens = for turn <- [first, second], do: Jason.decode!(Repo.reload!(turn).launch)["env"]["RAIL_MCP_TOKEN"]
    assert [first_token, second_token] = tokens
    refute first_token == second_token
  end

  test "writes the stream under the task's scratch directory, one file per run", %{
    run: run,
    scratch_path: scratch_path
  } do
    {:ok, os_process} = Tools.start_os_process(run, ["2"])

    assert os_process.stream_path == Path.join([scratch_path, "streams", "#{run.id}.ndjson"])
    assert File.exists?(os_process.stream_path)
    assert File.exists?("#{os_process.stream_path}.err")
  end

  test "runs the turn in the task's checkout, its output kept apart from its errors", %{
    run: run,
    checkout_path: checkout_path
  } do
    {:ok, os_process} = Tools.start_os_process(run, ["2"])

    assert %{"argv" => ["/bin/sleep", "2"], "cwd" => ^checkout_path, "stderr" => "separate"} =
             Jason.decode!(Repo.reload!(os_process).launch)
  end

  test "trusts the project's clone and the task's checkout in the backend's config", %{
    backend: backend,
    project: project,
    run: run,
    checkout_path: checkout_path
  } do
    {:ok, _os_process} = Tools.start_os_process(run, ["5"])

    %{"projects" => projects} =
      backend |> Backend.config_dir() |> Path.join(".claude.json") |> File.read!() |> Jason.decode!()

    assert %{"hasTrustDialogAccepted" => true} = projects[project.clone_path]
    assert %{"hasTrustDialogAccepted" => true} = projects[checkout_path]
  end

  # Linux refuses to exec with any one argument over 128KB, so a brief that inlines
  # an approved design's page used to die with E2BIG before the CLI ever ran.
  test "hands Claude its prompt on stdin, whatever its size", %{run: run} do
    prompt = String.duplicate("design ", 40_000)

    {:ok, os_process} = Tools.start_os_process(run, ["-p", prompt, "--verbose"])

    assert %{"argv" => [_claude, "-p", "--verbose"], "stdin" => stdin} = Jason.decode!(Repo.reload!(os_process).launch)
    assert Base.decode64!(stdin) == prompt
    assert File.read!("#{os_process.stream_path}.prompt") == prompt
  end

  # In argv the role prompt is in the agent's own command line, so a `pgrep -f`
  # for anything it mentions finds the agent, which then kills itself.
  test "hands Claude its role prompt in a file, out of its command line", %{run: run} do
    {:ok, os_process} =
      Tools.start_os_process(run, [
        "-p",
        "the brief",
        "--append-system-prompt",
        "Start it with mix phx.server.",
        "--verbose"
      ])

    system_prompt_path = "#{os_process.stream_path}.system-prompt"

    assert %{"argv" => [_claude, "-p", "--append-system-prompt-file", ^system_prompt_path, "--verbose"]} =
             Jason.decode!(Repo.reload!(os_process).launch)

    assert File.read!(system_prompt_path) == "Start it with mix phx.server."
  end

  test "leaves argv alone when it carries no prompt", %{run: run} do
    {:ok, os_process} = Tools.start_os_process(run, ["--model", "claude-opus-5-5", "--version"])

    assert %{"argv" => [_claude, "--model", "claude-opus-5-5", "--version"], "stdin" => nil} =
             Jason.decode!(Repo.reload!(os_process).launch)
  end

  test "with a missing backend binary reports error and settles the run", %{
    backend: backend,
    run: run,
    scope: scope
  } do
    missing_bin = "/path/to/nonexistent/cli_binary_xyz"
    {:ok, _backend} = Tools.update_backend(scope, backend, %{executable_path: missing_bin})

    result = Tools.start_os_process(run, ["--help"])

    assert {:error, {:spawn_failed, {:missing_binary, ^missing_bin, %OsProcess{status: :finished}}, %Run{}}} =
             result

    reloaded_run = Repo.get!(Run, run.id)
    assert reloaded_run.status == :finished
    assert reloaded_run.exit_code == -1
    assert reloaded_run.error =~ "No such CLI binary"
  end

  test "a Follower that will not start fails the run with the reason", %{run: run} do
    expect(FollowerSupervisor, :start_follower, fn _os_process -> {:error, :no_follower} end)

    assert {:error, {:spawn_failed, :no_follower, %Run{error: "Failed to spawn runner: :no_follower"}}} =
             Tools.start_os_process(run, ["2"])
  end

  test "hands the started row to a Follower", %{backend: %Backend{id: backend_id}, run: run} do
    test_pid = self()

    expect(FollowerSupervisor, :start_follower, fn followed ->
      send(test_pid, {:followed, followed})
      {:ok, test_pid}
    end)

    {:ok, os_process} = Tools.start_os_process(run, ["2"])

    # Everything the Follower needs rides on the row it is handed.
    assert_receive {:followed, followed}
    assert followed.id == os_process.id
    assert followed.stream_path == os_process.stream_path
    assert followed.sandbox_id == os_process.sandbox_id
    assert followed.run.id == run.id
    assert followed.backend_id == backend_id
  end

  test "a turn on a signed-out backend is held in line, and starts once the backend is signed in", %{
    backend: backend,
    run: run
  } do
    signed_out = Repo.update!(Backend.usage_changeset(backend, %{status: :signed_out}))

    assert {:ok, %OsProcess{id: held_id, status: :waiting_for_resources, sandbox_id: nil}} =
             Tools.start_os_process(run, ["2"])

    assert :waiting = run.id |> then(&Repo.get!(Run, &1)) |> Run.state()

    assert [
             "[rail] This turn is held, because the claude backend is signed out. " <>
               "It starts on its own once someone signs it in under Settings → Backends."
           ] = run |> Pipeline.list_run_events() |> Enum.map(& &1.line)

    Repo.update!(Backend.usage_changeset(signed_out, %{status: :ready}))

    assert %{^held_id => {:ok, %OsProcess{status: :running}}} = admit_sandboxes()
    assert %Run{status: :running} = Repo.get!(Run, run.id)
  end

  describe "across accounts" do
    # Each test sets up the accounts it ranks, so the one from the file's setup is gone.
    setup %{backend: backend} do
      Repo.delete!(backend)

      # `hours` from now, so a window's reset reads the way a probe stores it.
      %{
        at: fn hours ->
          DateTime.utc_now() |> DateTime.shift(second: round(hours * 3600)) |> DateTime.truncate(:second)
        end
      }
    end

    test "a new turn goes to the account whose weekly usage resets soonest, and is stamped with it", %{
      ready_backend: ready_backend,
      at: at,
      model: model,
      run: run
    } do
      later = ready_backend.(model, [{"Session", 90.0, at.(2)}, {"Weekly", 60.0, at.(120)}], %{label: "later"})
      %{id: soon_id} = ready_backend.(model, [{"Session", 90.0, at.(2)}, {"Weekly", 30.0, at.(6)}], %{label: "soon"})

      assert {:ok, %OsProcess{backend_id: ^soon_id, status: :running}} = Tools.start_os_process(run, ["2"])
      refute later.id == soon_id
    end

    test "an account nearly out of its 5-hour window gets no new turn while another has room in both", %{
      ready_backend: ready_backend,
      at: at,
      model: model,
      run: run
    } do
      _tight = ready_backend.(model, [{"Session", 10.0, at.(4)}, {"Weekly", 95.0, at.(100)}], %{})
      %{id: roomy_id} = ready_backend.(model, [{"Session", 70.0, at.(3)}, {"Weekly", 50.0, at.(72)}], %{})

      assert {:ok, %OsProcess{backend_id: ^roomy_id}} = Tools.start_os_process(run, ["2"])
    end

    test "four turns started together on two identical accounts split two and two", %{
      ready_backend: ready_backend,
      at: at,
      model: model,
      run: run
    } do
      windows = [{"Session", 80.0, at.(3)}, {"Weekly", 80.0, at.(48)}]
      %{id: first_id} = ready_backend.(model, windows, %{})
      %{id: second_id} = ready_backend.(model, windows, %{})

      runs =
        for _turn <- 1..3 do
          {:ok, other} =
            Pipeline.create_run(%{
              task_id: run.task_id,
              role_id: run.role_id,
              status: :starting,
              started_at: DateTime.utc_now()
            })

          other
        end

      placed =
        [run | runs]
        |> Elixir.Task.async_stream(&Tools.start_os_process(&1, ["2"]), max_concurrency: 4)
        |> Enum.map(fn {:ok, {:ok, %OsProcess{backend_id: backend_id}}} -> backend_id end)

      assert %{^first_id => 2, ^second_id => 2} = Enum.frequencies(placed)
    end

    test "an account with a window used up is skipped, and picked again once that window's reset has passed", %{
      ready_backend: ready_backend,
      at: at,
      model: model,
      run: run
    } do
      used_up = ready_backend.(model, [{"Weekly", 0.0, at.(10)}], %{})
      %{id: other_id} = ready_backend.(model, [{"Weekly", 20.0, at.(100)}], %{})

      assert {:ok, %OsProcess{backend_id: ^other_id}} = Tools.start_os_process(run, ["2"])

      %{id: used_up_id} =
        used_up
        |> Backend.usage_changeset(%{
          name: :claude,
          status: :ready,
          usage: [
            %{
              name: "Weekly",
              details: %{
                "windows" => [
                  %{"label" => "Weekly", "remaining_percent" => 0.0, "resets_at" => DateTime.to_iso8601(at.(-1))}
                ]
              }
            }
          ]
        })
        |> Repo.update!()

      {:ok, again} =
        Pipeline.create_run(%{
          task_id: run.task_id,
          role_id: run.role_id,
          status: :starting,
          started_at: DateTime.utc_now()
        })

      assert {:ok, %OsProcess{backend_id: ^used_up_id}} = Tools.start_os_process(again, ["2"])
    end

    test "signed-out and unavailable accounts are never picked, however much they have left", %{
      ready_backend: ready_backend,
      at: at,
      model: model,
      run: run
    } do
      _signed_out = ready_backend.(model, [], %{status: :signed_out})
      _unavailable = ready_backend.(model, [], %{status: :unavailable})
      %{id: ready_id} = ready_backend.(model, [{"Weekly", 5.0, at.(150)}], %{})

      assert {:ok, %OsProcess{backend_id: ^ready_id}} = Tools.start_os_process(run, ["2"])
    end

    test "with every account used up the turn waits for usage, holding nothing, until the earliest reset", %{
      ready_backend: ready_backend,
      at: at,
      model: model,
      run: run
    } do
      soonest = at.(2)
      _weekly = ready_backend.(model, [{"Weekly", 0.0, at.(30)}], %{})
      _session = ready_backend.(model, [{"Session", 0.0, soonest}], %{})
      _signed_out = ready_backend.(model, [], %{status: :signed_out})

      assert {:ok,
              %OsProcess{
                id: os_process_id,
                status: :waiting_for_usage,
                backend_id: nil,
                reserved_cpus: nil,
                run: %Run{status: :waiting_for_usage}
              }} = Tools.start_os_process(run, ["2"])

      assert %Run{status: :waiting_for_usage} = waiting = Repo.get!(Run, run.id)
      assert Run.state(waiting) == :waiting
      assert [line] = run |> Pipeline.list_run_events() |> Enum.map(& &1.line)
      assert line =~ "Every signed-in account offering #{model} has used up its usage"
      assert line =~ Calendar.strftime(soonest, "%-I:%M %p UTC on %b %-d")

      assert_enqueued(worker: StartAfterUsageReset, args: %{os_process_id: os_process_id}, scheduled_at: soonest)
      assert %{"argv" => ["2"], "token" => "" <> _token} = OsProcess.launch_spec(Repo.get!(OsProcess, os_process_id))
    end

    test "a resumed conversation stays on its account, and waits for that account's reset rather than moving", %{
      ready_backend: ready_backend,
      at: at,
      model: model,
      run: run
    } do
      %{id: home_id} = home = ready_backend.(model, [{"Weekly", 90.0, at.(10)}], %{label: "home"})
      _elsewhere = ready_backend.(model, [{"Weekly", 10.0, at.(150)}], %{label: "elsewhere"})

      assert {:ok, %OsProcess{id: first_id, backend_id: ^home_id}} = Tools.start_os_process(run, ["2"])
      OsProcess |> Repo.get!(first_id) |> OsProcess.changeset(%{status: :finished}) |> Repo.update!()
      {:ok, run} = Pipeline.update_run(Repo.get!(Run, run.id), %{conversation_id: "sess-home", status: :finished})

      # The other account now stands far higher, and the conversation still goes home.
      _higher = ready_backend.(model, [], %{label: "fresh"})
      reset = at.(5)

      home
      |> Backend.usage_changeset(%{
        name: :claude,
        status: :ready,
        usage: [
          %{
            name: "Weekly",
            details: %{
              "windows" => [%{"label" => "Weekly", "remaining_percent" => 1.0, "resets_at" => DateTime.to_iso8601(reset)}]
            }
          }
        ]
      })
      |> Repo.update!()

      assert {:ok, %OsProcess{id: second_id, backend_id: ^home_id, status: :running}} = Tools.start_os_process(run, ["2"])
      OsProcess |> Repo.get!(second_id) |> OsProcess.changeset(%{status: :finished}) |> Repo.update!()

      Backend
      |> Repo.get!(home_id)
      |> Backend.usage_changeset(%{
        name: :claude,
        status: :ready,
        usage: [
          %{
            name: "Weekly",
            details: %{
              "windows" => [%{"label" => "Weekly", "remaining_percent" => 0.0, "resets_at" => DateTime.to_iso8601(reset)}]
            }
          }
        ]
      })
      |> Repo.update!()

      assert {:ok, %OsProcess{id: waiting_id, status: :waiting_for_usage, backend_id: ^home_id}} =
               Tools.start_os_process(run, ["2"])

      assert_enqueued(worker: StartAfterUsageReset, args: %{os_process_id: waiting_id}, scheduled_at: reset)

      assert run |> Pipeline.list_run_events() |> List.last() |> Map.fetch!(:line) =~
               "This conversation lives on Claude Code · home"
    end

    test "a resumed conversation whose account is signed out is held there, not moved", %{
      ready_backend: ready_backend,
      model: model,
      run: run
    } do
      %{id: home_id} = home = ready_backend.(model, [], %{label: "home"})
      assert {:ok, %OsProcess{id: first_id}} = Tools.start_os_process(run, ["2"])
      OsProcess |> Repo.get!(first_id) |> OsProcess.changeset(%{status: :finished}) |> Repo.update!()
      {:ok, run} = Pipeline.update_run(Repo.get!(Run, run.id), %{conversation_id: "sess-home", status: :finished})
      home |> Backend.usage_changeset(%{name: :claude, status: :signed_out}) |> Repo.update!()
      _other = ready_backend.(model, [], %{})

      assert {:ok, %OsProcess{status: :waiting_for_resources, backend_id: ^home_id}} = Tools.start_os_process(run, ["2"])

      assert run |> Pipeline.list_run_events() |> List.last() |> Map.fetch!(:line) =~
               "is held, because the home backend is signed out"
    end

    test "a resumed conversation whose account Rail cannot run fails, naming that account", %{
      ready_backend: ready_backend,
      model: model,
      run: run
    } do
      home = ready_backend.(model, [], %{label: "home"})
      assert {:ok, %OsProcess{id: first_id}} = Tools.start_os_process(run, ["2"])
      OsProcess |> Repo.get!(first_id) |> OsProcess.changeset(%{status: :finished}) |> Repo.update!()
      {:ok, run} = Pipeline.update_run(Repo.get!(Run, run.id), %{conversation_id: "sess-home", status: :finished})
      home |> Backend.usage_changeset(%{name: :claude, status: :not_configured}) |> Repo.update!()

      assert {:error,
              {:spawn_failed, "This conversation lives on Claude Code · home, which Rail cannot run." <> _how, %Run{}}} =
               Tools.start_os_process(run, ["2"])

      assert %Run{error: "This conversation lives on Claude Code · home" <> _rest} = Repo.get!(Run, run.id)
    end

    test "with no account that can run the model the run fails at once, naming it", %{
      ready_backend: ready_backend,
      model: model,
      role: role,
      run: run
    } do
      # One that cannot run is no more use than none.
      _unconfigured = ready_backend.(model, [], %{status: :not_configured})

      error =
        "No signed-in account offers #{model}. Sign one in on Settings › Backends, or pick another model for #{role.name}."

      assert {:error, {:spawn_failed, ^error, %Run{error: ^error}}} = Tools.start_os_process(run, ["2"])
      assert %Run{error: ^error, status: :finished} = settled = Repo.get!(Run, run.id)
      assert Run.state(settled) == :failed

      assert [%OsProcess{status: :finished, ended_reason: :failed_to_start}] =
               Repo.all(from p in OsProcess, where: p.run_id == ^run.id)
    end
  end
end
