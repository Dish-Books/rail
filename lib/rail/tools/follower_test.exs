defmodule Rail.Tools.FollowerTest do
  use Rail.DataCase, async: false

  import Rail.Pipeline.Utils.QuestionQueue

  alias Rail.Issues
  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task, as: PipelineTask
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Follower
  alias Rail.Tools.FollowerSupervisor
  alias Rail.Tools.RunnerRegistry
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.BrowserSession
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox

  setup :set_mimic_global

  setup %{project: project} do
    test_pid = self()

    stub(FollowerSupervisor, :start_follower, fn os_process, opts ->
      if self() == test_pid,
        do: call_original(FollowerSupervisor, :start_follower, [os_process, opts]),
        else: {:ok, self()}
    end)

    stub(Rail.Git, :read_default_branch_file, fn _project, path -> {:error, "fatal: path '#{path}' does not exist"} end)

    {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)

    tmp_dir = Path.join(System.tmp_dir!(), "follower_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)

    issue =
      %Issue{origin: :form}
      |> Issue.changeset(%{
        project_id: project.id,
        identifier: "FOL-#{System.unique_integer([:positive])}",
        title: "Follower Issue",
        state: :todo
      })
      |> Repo.insert!()

    task =
      %PipelineTask{}
      |> PipelineTask.changeset(
        %{
          issue_id: issue.id,
          stage: :engineer,
          branch_name: "follower-#{System.unique_integer([:positive])}",
          checkout_path: Path.join(tmp_dir, "checkout"),
          scratch_path: Path.join(tmp_dir, "scratch")
        },
        project.id
      )
      |> Repo.insert!()

    run =
      %Run{}
      |> Run.changeset(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})
      |> Repo.insert!()
      |> Repo.preload(:role)

    sandbox = running_sandbox(task.id)
    exec = %{"argv" => ["claude"], "env" => %{}, "cwd" => "/workspace", "stderr" => "separate"}
    stream_path = Path.join(tmp_dir, "test.ndjson")
    File.write!(stream_path, "")

    os_process =
      %OsProcess{}
      |> OsProcess.changeset(%{
        run_id: run.id,
        task_id: run.task_id,
        stream_path: stream_path,
        status: :running,
        started_at: DateTime.utc_now(),
        sandbox_id: sandbox.id,
        launch: Jason.encode!(exec)
      })
      |> Repo.insert!()

    {:ok, _owner} = Registry.register(RunnerRegistry, sandbox.id, nil)
    Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run.id}")
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    %{
      exec: exec,
      os_process: os_process,
      role: role,
      run: run,
      sandbox: sandbox,
      stream_path: stream_path,
      task: task,
      tmp_dir: tmp_dir
    }
  end

  test "follows the runner, logs what it sends in batches, says what is safe once committed, and settles on its exit",
       %{exec: exec, os_process: %OsProcess{id: id} = os_process, run: run} do
    {:ok, follower} =
      FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20, batch_interval_ms: 30)

    assert_receive {:follow, ^follower, ^id, 0, 0, ^exec}
    send(follower, {:runner_started, id, 99})
    eventually(fn -> assert %OsProcess{launch: nil} = Repo.reload!(os_process) end)

    first = ~s({"type":"system","subtype":"init","session_id":"sess-sock"})
    send(follower, {:runner_data, id, 1, 0, first <> "\nhalf"})
    send(follower, {:runner_data, id, 1, 0, first <> "\n"})
    send(follower, {:runner_data, id, 1, byte_size(first) + 5, " line\n"})
    send(follower, {:runner_data, id, 1, 0, "old"})
    send(follower, {:runner_data, id, 2, 0, "boom\n"})
    send(follower, {:runner_data, id, 2, 2, "om\nagain\n"})

    total = byte_size(first) + 1 + byte_size("half line\n")
    assert_receive {:ack_proc, ^id, 2, 5}
    assert_receive {:ack_proc, ^id, 2, 11}
    assert_receive {:ack_proc, ^id, 1, ^total}, 1_000
    assert_receive {:run_events, _run_id, [_init, _half_line]}

    assert [^first, "half line"] = Enum.map(Pipeline.list_run_events(run), & &1.line)
    assert %Follower{partial_line: "", event_state: %{conversation_id: "sess-sock"}} = :sys.get_state(follower)

    send(follower, {:runner_exit, id, %{code: 1, oom: false, out: total, err: 11}})
    assert_receive {:done, ^id}
    assert_receive {:os_process_finished, %OsProcess{exit_code: 1, ended_reason: :finished}, %{error: "boom\nagain"}}
    assert {:ok, %Run{conversation_id: "sess-sock"}} = Pipeline.get_run(run.id)
  end

  test "a Follower that crashes comes back where it left off and logs nothing twice", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    {:ok, follower} =
      FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20, batch_interval_ms: 30)

    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}
    line1 = ~s({"type":"system","subtype":"init","session_id":"sess-crash-1"})
    send(follower, {:runner_data, id, 1, 0, line1 <> "\n"})
    assert_receive {:run_events, _run_id, [%{line: ^line1}]}, 5_000
    logged = byte_size(line1) + 1
    assert %OsProcess{stream_offset: ^logged} = Repo.reload!(os_process)

    Process.exit(follower, :kill)

    assert_receive {:follow, restarted, ^id, 0, 0, _exec}, 5_000
    assert restarted != follower
    line2 = ~s({"type":"assistant","message":{"content":[{"type":"text","text":"after the crash"}]}})
    send(restarted, {:runner_data, id, 1, 0, "#{line1}\n#{line2}\n"})

    assert_receive {:run_events, _run_id, [%{line: ^line2}]}, 5_000
    assert [^line1, ^line2] = Enum.map(Pipeline.list_run_events(run), & &1.line)
    assert %{event_state: %{conversation_id: "sess-crash-1"}} = :sys.get_state(restarted)
    FollowerSupervisor.stop_follower(restarted)
  end

  test "a screenshot longer than the runner's window streams through, and is logged without its picture", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    {:ok, follower} =
      FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20, batch_interval_ms: 30)

    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}

    init = ~s({"type":"system","subtype":"init","session_id":"sess-shot"})
    picture = Base.encode64(:crypto.strong_rand_bytes(1_200_000))

    screenshot =
      Jason.encode!(%{
        "type" => "user",
        "message" => %{
          "role" => "user",
          "content" => [
            %{
              "tool_use_id" => "toolu_shot",
              "type" => "tool_result",
              "content" => [%{"type" => "image", "source" => %{"type" => "base64", "data" => picture}}]
            }
          ]
        }
      })

    result = ~s({"type":"result","subtype":"success","is_error":false})
    stream = Enum.join([init, screenshot, result], "\n") <> "\n"
    assert byte_size(screenshot) > 1_048_576

    {0, 0}
    |> Stream.iterate(fn {sent, acked} ->
      if sent < acked + 1_048_576 do
        size = Enum.min([65_536, byte_size(stream) - sent, acked + 1_048_576 - sent])
        send(follower, {:runner_data, id, 1, sent, binary_part(stream, sent, size)})
        {sent + size, acked}
      else
        assert_receive {:ack_proc, ^id, 1, offset} when offset > acked, 1_000
        {sent, offset}
      end
    end)
    |> Enum.find(fn {sent, _acked} -> sent == byte_size(stream) end)

    assert_receive {:ack_proc, ^id, 1, offset} when offset == byte_size(stream), 2_000
    assert [^init, logged, ^result] = Enum.map(Pipeline.list_run_events(run), & &1.line)
    refute logged =~ picture

    assert %{"message" => %{"content" => [%{"content" => [%{"source" => %{"data" => "omitted"}}]}]}} =
             Jason.decode!(logged)

    assert %Follower{partial_line: "", event_state: %{saw_result: true}} = :sys.get_state(follower)
    FollowerSupervisor.stop_follower(follower)
  end

  test "a Follower that comes back closes nothing for a subagent that answered before it", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run,
    task: task
  } do
    %BrowserSession{}
    |> BrowserSession.changeset(%{task_id: task.id, name: "explorer-1", status: :running})
    |> Repo.insert!()

    seen =
      Enum.map_join(
        [
          %{
            type: "assistant",
            message: %{
              content: [
                %{
                  type: "tool_use",
                  id: "toolu_1",
                  name: "Agent",
                  input: %{subagent_type: "explorer", description: "explorer-1: Check 1"}
                }
              ]
            }
          },
          %{type: "user", message: %{content: [%{type: "tool_result", tool_use_id: "toolu_1", content: "Done."}]}}
        ],
        &(Jason.encode!(&1) <> "\n")
      )

    os_process = os_process |> OsProcess.changeset(%{stream_offset: byte_size(seen)}) |> Repo.update!()

    {:ok, follower} =
      FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20, batch_interval_ms: 30)

    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}
    line = ~s({"type":"assistant","message":{"content":[{"type":"text","text":"on with the round"}]}})
    send(follower, {:runner_data, id, 1, 0, seen <> line <> "\n"})

    assert_receive {:run_events, _run_id, [%{line: ^line}]}, 5_000
    assert [%BrowserSession{status: :running}] = Repo.all(from s in BrowserSession, where: s.task_id == ^task.id)
    FollowerSupervisor.stop_follower(follower)
  end

  test "an exit settles the run with what the stream and stderr said, drops its launch, and the Follower stops", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    follower_ref = Process.monitor(follower)
    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}

    line =
      ~s({"type":"result","subtype":"success","session_id":"sess-exit-1","usage":{"input_tokens":50,"output_tokens":25}})

    send(follower, {:runner_data, id, 1, 0, line <> "\n"})
    send(follower, {:runner_data, id, 2, 0, "warning: minor deprecation\n"})
    send(follower, {:runner_exit, id, %{code: 0, oom: false}})

    assert_receive {:os_process_finished, %OsProcess{status: :finished}, outcome}, 5_000
    assert outcome.conversation_id == "sess-exit-1"
    assert %Run.Usage{input_tokens: 50, output_tokens: 25} = outcome.usage
    assert outcome.error =~ "warning: minor deprecation"

    assert {:ok, %Run{status: :finished, conversation_id: "sess-exit-1", usage: %{input_tokens: 50}}} =
             Pipeline.get_run(run.id)

    assert %OsProcess{launch: nil} = Repo.reload!(os_process)

    assert_receive {:DOWN, ^follower_ref, :process, ^follower, :normal}, 5_000
  end

  test "a turn whose token Claude refused signs its account out", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    backend = Repo.get!(Backend, "bkd_test_seed")
    os_process = os_process |> Ecto.Changeset.change(backend_id: backend.id) |> Repo.update!()
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}

    refused =
      ~s({"type":"result","subtype":"success","is_error":true,"error":"authentication_failed","result":"Invalid bearer token"}\n)

    send(follower, {:runner_data, id, 1, 0, refused})
    send(follower, {:runner_exit, id, %{code: 1, oom: false}})

    assert_receive {:os_process_finished, _finished, %{error: error}}, 5_000
    assert error =~ "Invalid bearer token"
    assert %{status: :signed_out, session_lost_at: %DateTime{}} = Repo.get!(Backend, backend.id)
  end

  test "a turn that ends on its account's usage limit hands the limit on with its outcome", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}

    limited =
      ~s({"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1796857800,"rateLimitType":"five_hour"}}\n) <>
        ~s({"type":"result","subtype":"success","is_error":true,"api_error":"usage_limit_reached","result":"You've hit your 5-hour limit"}\n)

    send(follower, {:runner_data, id, 1, 0, limited})
    send(follower, {:runner_exit, id, %{code: 0, oom: false}})

    assert_receive {:os_process_finished, _finished, %{usage_limit: limit}}, 5_000
    assert limit == %{type: "five_hour", resets_at: ~U[2026-12-09 23:10:00Z]}
  end

  test "lenient UTF-8 handles invalid byte sequences gracefully", %{os_process: %OsProcess{id: id} = os_process, run: run} do
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}

    send(
      follower,
      {:runner_data, id, 1, 0,
       <<(~s({"type":"assistant","message":{"content":[{"type":"text","text":"bad )), 255, " byte\"}]}}\n">>}
    )

    eventually(fn ->
      assert %Follower{event_state: %{assistant_text: text}} = :sys.get_state(follower)
      assert text =~ "bad" and text =~ "byte"
    end)

    FollowerSupervisor.stop_follower(follower)
  end

  test "ignores info messages it does not recognize", %{os_process: os_process, run: run} do
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 50_000)
    send(follower, {:EXIT, spawn(fn -> :ok end), :normal})
    send(follower, :unknown_message)

    assert %Follower{partial_line: "", event_state: %{conversation_id: nil}} = :sys.get_state(follower)
    assert Process.alive?(follower)
    FollowerSupervisor.stop_follower(follower)
  end

  test "a stop signals the process in its sandbox, kills it after the grace, and settles it", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}

    assert {:ok, %OsProcess{status: :finished, ended_reason: :stopped}} =
             Tools.stop_os_process(system_scope(), os_process, grace_period: 10)

    assert_receive {:signal, ^id, "TERM"}
    assert_receive {:signal, ^id, "KILL"}
    assert {:ok, %Run{status: :finished}} = Pipeline.get_run(run.id)
  end

  test "a stop records who asked for it", %{os_process: os_process, run: run} do
    id = System.unique_integer([:positive])

    {:ok, %{id: user_id} = user} =
      Rail.Users.register_oauth_user(%{
        github_id: "follower_stop_#{id}",
        login: "follower_stop_#{id}",
        name: "Lucas Stellet",
        email: "follower_stop_#{id}@example.com"
      })

    {:ok, _follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)

    assert {:ok, %OsProcess{ended_reason: :stopped, stopped_by_id: ^user_id}} =
             Tools.stop_os_process(Rail.Scope.for_user(user), os_process, grace_period: 10)
  end

  test "a stop with no Follower left settles the row itself", %{os_process: os_process, run: run} do
    {:ok, _follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 30)

    {:ok, stopped} = Follower.stop_os_process(os_process)
    assert stopped.status == :finished

    assert {:ok, %OsProcess{status: :finished}} = Follower.stop_os_process(stopped)
  end

  test "a stop that hands the turn over says so on the row", %{os_process: os_process, run: run} do
    {:ok, _follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 30)

    assert {:ok, %OsProcess{ended_reason: :handed_over}} =
             Follower.stop_os_process(os_process, ended_reason: :handed_over, grace_period: 50)

    assert {:ok, %OsProcess{ended_reason: :handed_over}} =
             Follower.stop_os_process(Repo.reload!(os_process), ended_reason: :handed_over, grace_period: 50)
  end

  test "a stop with no Follower and no runner connected still settles the process", %{
    os_process: os_process,
    sandbox: sandbox
  } do
    Registry.unregister(RunnerRegistry, sandbox.id)

    assert {:ok, %OsProcess{status: :finished, ended_reason: :stopped}} =
             Tools.stop_os_process(system_scope(), os_process, grace_period: 10)

    refute_received {:signal, _id, _signal}
  end

  test "a process whose row is already gone stops its Follower without settling anything", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    Repo.delete!(os_process)
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    follower_ref = Process.monitor(follower)
    assert_receive {:follow, ^follower, ^id, 0, 0, nil}

    send(follower, {:runner_exit, id, %{code: 0, oom: false}})
    assert_receive {:DOWN, ^follower_ref, :process, ^follower, :normal}, 5_000
    refute_received {:os_process_finished, _os_process, _outcome}
  end

  test "a process another Follower already settled is not settled again", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    settled = Repo.update!(OsProcess.changeset(os_process, %{status: :finished, exit_code: 0, ended_reason: :finished}))
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    follower_ref = Process.monitor(follower)
    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}

    send(follower, {:runner_lost, id})
    assert_receive {:DOWN, ^follower_ref, :process, ^follower, :normal}, 5_000
    refute_received {:os_process_finished, _os_process, _outcome}
    assert %OsProcess{status: :finished, exit_code: 0, ended_reason: :finished} = Repo.reload!(settled)
    assert %Run{status: :running} = Repo.reload!(run)
  end

  describe "an agent's exit" do
    setup %{os_process: %OsProcess{id: id} = os_process, run: run} do
      {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
      assert_receive {:follow, ^follower, ^id, 0, 0, _exec}
      %{follower: follower, id: id}
    end

    test "with a clean result and status is no error", %{follower: follower, id: id} do
      send(follower, {:runner_data, id, 1, 0, ~s({"type":"result","subtype":"success","is_error":false}\n)})
      send(follower, {:runner_exit, id, %{code: 0, oom: false}})
      assert_receive {:os_process_finished, %OsProcess{status: :finished}, %{exit_code: 0, error: nil}}, 5_000
    end

    test "with nothing said is its exit code alone", %{follower: follower, id: id} do
      send(follower, {:runner_exit, id, %{code: 3, oom: false}})
      assert_receive {:os_process_finished, _finished, %{exit_code: 3, error: "Exited with code 3"}}, 5_000
    end

    test "with a result error is that error", %{follower: follower, id: id} do
      send(follower, {:runner_data, id, 1, 0, ~s({"type":"result","subtype":"error","is_error":true}\n)})
      send(follower, {:runner_exit, id, %{code: 1, oom: false}})
      assert_receive {:os_process_finished, _finished, %{error: "claude reported error"}}, 5_000
    end

    test "with a result error and stderr is both", %{follower: follower, id: id} do
      send(follower, {:runner_data, id, 1, 0, ~s({"type":"result","subtype":"error","is_error":true}\n)})
      send(follower, {:runner_data, id, 2, 0, "stderr text here\n"})
      send(follower, {:runner_exit, id, %{code: 1, oom: false}})
      assert_receive {:os_process_finished, _finished, %{error: "claude reported error\nstderr text here"}}, 5_000
    end

    test "on a prompt too long fails, saying so, even though its process exited cleanly", %{
      follower: follower,
      id: id
    } do
      line =
        ~s({"type":"result","subtype":"success","is_error":false,"terminal_reason":"prompt_too_long","result":"Prompt is too long"}\n)

      send(follower, {:runner_data, id, 1, 0, line})
      send(follower, {:runner_exit, id, %{code: 0, oom: false}})

      assert_receive {:os_process_finished, _finished,
                      %{error: "the prompt was too long for the model: Prompt is too long", exit_code: 1}},
                     5_000
    end

    test "killed for its node's memory says so", %{follower: follower, id: id} do
      send(follower, {:runner_exit, id, %{code: 137, oom: true}})

      assert_receive {:os_process_finished, %OsProcess{exit_code: 137, ended_reason: :out_of_memory},
                      %{error: "Killed: its node ran out of memory."}},
                     5_000
    end

    test "killed some other way reads as killed", %{follower: follower, id: id} do
      send(follower, {:runner_exit, id, %{code: 137, oom: false}})
      assert_receive {:os_process_finished, %OsProcess{exit_code: 137, ended_reason: :killed}, _outcome}, 5_000
    end

    test "with plain output updates the run with no usage", %{follower: follower, id: id, run: run} do
      send(follower, {:runner_data, id, 1, 0, "plain non-json log line\n"})
      send(follower, {:runner_exit, id, %{code: 0, oom: false}})
      assert_receive {:os_process_finished, _finished, _outcome}, 5_000
      assert {:ok, %Run{status: :finished, usage: %Run.Usage{input_tokens: 0}}} = Pipeline.get_run(run.id)
    end
  end

  test "a run already holding a conversation keeps it, whatever a later process reports", %{
    role: role,
    sandbox: sandbox,
    stream_path: stream_path
  } do
    for {held, reported} <- [{"sess-orig", "sess-updated"}, {"sess-same", "sess-same"}] do
      task_id = UXID.generate!(prefix: "tsk")

      {:ok, run} =
        Pipeline.create_run(%{
          task_id: task_id,
          role_id: role.id,
          status: :running,
          started_at: DateTime.utc_now(),
          conversation_id: held
        })

      Pipeline.append_run_events(run.id, nil, ["Completed task implementation successfully."])
      Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run.id}")

      %OsProcess{id: id} =
        os_process =
        Repo.insert!(%OsProcess{
          run_id: run.id,
          task_id: task_id,
          stream_path: stream_path,
          status: :running,
          started_at: DateTime.utc_now(),
          sandbox_id: sandbox.id
        })

      {:ok, follower} =
        FollowerSupervisor.start_follower(%{os_process | run: Repo.preload(run, :role)}, tail_interval_ms: 20)

      assert_receive {:follow, ^follower, ^id, 0, 0, nil}
      send(follower, {:runner_data, id, 1, 0, ~s({"type":"system","subtype":"init","session_id":"#{reported}"}\n)})
      send(follower, {:runner_exit, id, %{code: 0, oom: false}})

      assert_receive {:os_process_finished, %OsProcess{id: ^id}, _outcome}, 5_000
      assert {:ok, %Run{conversation_id: ^held}} = Pipeline.get_run(run.id)
    end
  end

  test "questions asked through the tool become the round, and park the run, when its process exits", %{
    sandbox: sandbox,
    stream_path: stream_path
  } do
    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Follower Project 12502",
        github_repo: "org/follower-12502",
        github_installation_id: 12_502,
        key: "P12502",
        default_branch: "main"
      })

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        cli: :claude,
        name: "Role 12503",
        model: "claude-opus-5-5",
        system_prompt: "You are an expert agent for role 12503.",
        stage: :engineer
      })

    {:ok, issue} =
      Issues.create_issue(system_scope(), project, %{origin: :form, title: "Issue", description: "Task 12505"})

    {:ok, task} = Pipeline.create_task(issue, :plan)
    {:ok, task} = Pipeline.update_task(task, %{stage: :engineer})

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    Pipeline.append_run_events(run.id, nil, ["Completed task implementation successfully."])
    Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{run.id}")

    %OsProcess{id: id} =
      os_process =
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: task.id,
        stream_path: stream_path,
        status: :running,
        started_at: DateTime.utc_now(),
        sandbox_id: sandbox.id
      })

    {:ok, _asked} =
      Pipeline.ask_questions(run, [
        %{"prompt" => "Which db to choose?", "options" => ["PG", "MySQL"]},
        %{"prompt" => "Ship behind a flag?"}
      ])

    {:ok, follower} =
      FollowerSupervisor.start_follower(%{os_process | run: Repo.preload(run, :role)}, tail_interval_ms: 20)

    assert_receive {:follow, ^follower, ^id, 0, 0, nil}
    send(follower, {:runner_exit, id, %{code: 0, oom: false}})
    assert_receive {:os_process_finished, _os_process, _outcome}, 5_000

    assert Enum.map(pending_questions(task.id), & &1.prompt) == ["Which db to choose?", "Ship behind a flag?"]
    assert Repo.reload!(run).status == :blocked_on_input
  end

  describe "a command" do
    setup %{os_process: os_process} do
      %{os_process: Repo.update!(OsProcess.changeset(os_process, %{kind: :setup}))}
    end

    test "has its exit status as the whole of its outcome, kept on its row", %{
      os_process: %OsProcess{id: id} = os_process,
      run: run
    } do
      {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
      assert_receive {:follow, ^follower, ^id, 0, 0, _exec}
      send(follower, {:runner_data, id, 2, 0, "this is only its log\n"})
      send(follower, {:runner_exit, id, %{code: 3, oom: false}})

      assert_receive {:os_process_finished, %OsProcess{exit_code: 3}, %{exit_code: 3, error: "Exited with code 3"}},
                     5_000
    end

    test "still running at its deadline is stopped", %{os_process: %OsProcess{id: id} = os_process, run: run} do
      os_process =
        os_process
        |> OsProcess.changeset(%{deadline_at: DateTime.shift(DateTime.utc_now(), second: -1)})
        |> Repo.update!()

      {:ok, _follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)

      assert_receive {:os_process_finished, %OsProcess{exit_code: 124, ended_reason: :timed_out},
                      %{error: "Timed out, so it was stopped."}},
                     5_000

      assert_received {:signal, ^id, "TERM"}
    end
  end

  test "an agent whose CLI outlives its result is ended after a short grace and settles as finished", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    {:ok, follower} =
      FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 10, result_grace_ms: 100)

    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}
    send(follower, {:runner_data, id, 1, 0, ~s({"type":"result","subtype":"success","is_error":false}\n)})

    assert_receive {:os_process_finished, %OsProcess{exit_code: 0, ended_reason: :finished}, %{exit_code: 0, error: nil}},
                   5_000

    assert_received {:signal, ^id, "TERM"}
  end

  test "an agent whose CLI outlives a failed result settles with that failure and no status of its own", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    {:ok, follower} =
      FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 10, result_grace_ms: 100)

    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}
    send(follower, {:runner_data, id, 1, 0, ~s({"type":"result","subtype":"error","is_error":true}\n)})

    assert_receive {:os_process_finished, %OsProcess{exit_code: -1}, %{exit_code: -1, error: "claude reported error"}},
                   5_000
  end

  test "a process that settles gives the Mac it was lent back", %{
    os_process: %OsProcess{id: id, task_id: task_id} = os_process,
    run: run
  } do
    {host, _token} = mac_host()
    connect_host(host.id, self(), %{"create" => {:ok, %{"user" => "rail-follower"}}})
    {:ok, grant, _files} = Tools.grant_mac(os_process, platform: :ios)

    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}
    send(follower, {:runner_exit, id, %{code: 0, oom: false}})

    assert_receive {:os_process_finished, _finished, _outcome}, 5_000
    assert %MacGrant{released_at: %DateTime{}} = Repo.reload!(grant)
    assert_receive {:host_got, {:tell, "stop", %{sandbox: ^task_id}}}
  end

  test "an agent's conversation stays on its task's disk: nothing of it is brought to Rail", %{
    os_process: os_process,
    run: run
  } do
    {:ok, backend} =
      Tools.create_backend(system_scope(), %{name: :claude, executable_path: "/usr/bin/true", label: "Kept"})

    %OsProcess{id: id} =
      os_process = os_process |> OsProcess.changeset(%{kind: :agent, backend_id: backend.id}) |> Repo.update!()

    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}
    send(follower, {:runner_data, id, 1, 0, ~s({"type":"system","subtype":"init","session_id":"sess-kept"}\n)})
    assert_receive {:ack_proc, ^id, 1, _offset}
    send(follower, {:runner_exit, id, %{code: 0, oom: false}})

    assert_receive {:os_process_finished, %OsProcess{}, _outcome}
    refute_received {:transfer, _from, _ref, _request}
  end

  test "a Follower that starts on a process partly logged hears all of it again, and logs only the rest", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    Pipeline.append_run_events(run.id, id, ["one"])
    Repo.update!(OsProcess.changeset(os_process, %{stream_offset: 4}))

    {:ok, follower} =
      FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20, batch_interval_ms: 30)

    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}
    send(follower, {:runner_data, id, 1, 0, "one\ntwo\n"})
    assert_receive {:ack_proc, ^id, 1, 4}
    assert_receive {:ack_proc, ^id, 1, 8}, 1_000
    assert ["one", "two"] = Enum.map(Pipeline.list_run_events(run), & &1.line)
    FollowerSupervisor.stop_follower(follower)
  end

  test "a runner that comes back is followed again, and one that goes is waited for", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run,
    sandbox: sandbox
  } do
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}

    send(follower, {:runner_up, self()})
    refute_receive {:follow, _follower, _id, _out, _err, _exec}, 100

    send(follower, {:runner_down, id})
    Registry.unregister(RunnerRegistry, sandbox.id)
    test_pid = self()

    conn =
      spawn(fn ->
        receive do
          message -> send(test_pid, {:new_conn, message})
        end
      end)

    send(follower, {:runner_up, conn})
    assert_receive {:new_conn, {:follow, ^follower, ^id, 0, 0, _exec}}

    eventually(fn -> assert :sys.get_state(follower).conn == nil end)
    assert Process.alive?(follower)
    FollowerSupervisor.stop_follower(follower)
  end

  test "a process the runner does not have settles as one that lost its sandbox, and a failed checkout as failed", %{
    os_process: %OsProcess{id: id} = os_process,
    run: run
  } do
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}
    send(follower, {:runner_lost, id})

    assert_receive {:os_process_finished, %OsProcess{exit_code: -1, ended_reason: :sandbox_lost},
                    %{error: "The sandbox no longer had this command."}}

    Repo.update!(OsProcess.changeset(Repo.reload!(os_process), %{status: :running}))
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)
    assert_receive {:follow, ^follower, ^id, 0, 0, _exec}
    send(follower, {:runner_failed, id, "Could not check the task out in its sandbox: gone"})

    assert_receive {:os_process_finished, %OsProcess{exit_code: -1, ended_reason: :finished},
                    %{error: "Could not check the task out" <> _rest}}
  end

  describe "with no runner connected" do
    setup %{sandbox: sandbox} do
      Registry.unregister(RunnerRegistry, sandbox.id)
      :ok
    end

    test "a process settles with what its sandbox's pod last said once the sandbox stops", %{
      os_process: os_process,
      run: run,
      sandbox: sandbox
    } do
      {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)

      eventually(fn ->
        assert %Follower{resumed?: true, checked_at: checked_at} = :sys.get_state(follower)
        assert is_integer(checked_at)
      end)

      Repo.update!(Sandbox.changeset(sandbox, %{status: :stopped, note: "The node it was on went away."}))

      assert_receive {:os_process_finished, %OsProcess{exit_code: -1, ended_reason: :sandbox_lost},
                      %{error: "The node it was on went away."}},
                     3_000
    end

    test "a process whose sandbox stopped saying nothing settles as stopped", %{
      os_process: os_process,
      run: run,
      sandbox: sandbox
    } do
      Repo.update!(Sandbox.changeset(sandbox, %{status: :stopped}))
      {:ok, _follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 20)

      assert_receive {:os_process_finished, %OsProcess{exit_code: -1, ended_reason: :sandbox_lost},
                      %{error: "Its sandbox's pod stopped."}},
                     2_000
    end

    test "a process whose sandbox is gone settles as gone", %{os_process: os_process, run: run} do
      {:ok, _follower} =
        FollowerSupervisor.start_follower(%{os_process | run: run, sandbox_id: "sbx_gone"}, tail_interval_ms: 20)

      assert_receive {:os_process_finished, %OsProcess{exit_code: -1, ended_reason: :sandbox_lost},
                      %{error: "Its sandbox is gone."}},
                     2_000
    end
  end

  test "a runner saying it is back before the Follower has read its row waits for the Follower's first look", %{
    os_process: os_process,
    run: run
  } do
    {:ok, follower} = FollowerSupervisor.start_follower(%{os_process | run: run}, tail_interval_ms: 60_000)
    send(follower, {:runner_up, self()})
    refute_receive {:follow, _follower, _id, _out, _err, _exec}, 100
    FollowerSupervisor.stop_follower(follower)
  end
end
