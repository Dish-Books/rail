defmodule Rail.Tools.Actions.RunAgentTest do
  use Rail.DataCase, async: false

  alias Rail.Mcp.RunContext
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Clients.Kube
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.Sandbox

  @moduletag :real_spawn

  setup %{project: project} do
    dir = Path.join(System.tmp_dir!(), "run_agent_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    script = "/usr/local/bin/claude"
    File.write!(Path.join(dir, "thread.md"), "the thread")
    File.mkdir_p!(Path.join(dir, "images"))
    File.write!(Path.join(dir, "images/1.png"), "png")

    Repo.update!(Ecto.Changeset.change(project, sandbox_image: "registry.test/app:1"))

    model = "claude-run-agent-#{System.unique_integer([:positive])}"
    {:ok, triage} = Rail.Roles.get_role(project_id: project.id, stage: :triage)
    role = %{triage | name: "Triage", cli: :claude, model: model}

    account = fn offered, windows, attrs ->
      {:ok, backend} =
        Tools.create_backend(system_scope(), %{
          name: :claude,
          label: attrs[:label],
          executable_path: script,
          models: [%{id: offered}]
        })

      reported =
        for {label, left, at} <- windows do
          %{
            name: label,
            details: %{
              "windows" => [
                %{"label" => label, "remaining_percent" => left, "resets_at" => at && DateTime.to_iso8601(at)}
              ]
            }
          }
        end

      Repo.update!(Backend.usage_changeset(backend, %{name: :claude, status: attrs[:status] || :ready, usage: reported}))
    end

    resets_at = DateTime.utc_now() |> DateTime.shift(hour: 3) |> DateTime.truncate(:second)
    info = %{"status" => "rejected", "rateLimitType" => "five_hour", "resetsAt" => DateTime.to_unix(resets_at)}

    result = %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "api_error" => "usage_limit_reached",
      "result" => "You've hit your 5-hour limit"
    }

    limited =
      Enum.map_join([%{"type" => "rate_limit_event", "rate_limit_info" => info}, result], &(Jason.encode!(&1) <> "\n"))

    %{
      account: account,
      backend: account.(model, [], %{}),
      dir: dir,
      limited: limited,
      project: project,
      resets_at: resets_at,
      role: role,
      script: script
    }
  end

  test "runs in a pod of its own on its project's image, holding no login, the pass's folder sent in as files", %{
    backend: backend,
    dir: dir,
    role: role
  } do
    stub_pass_pod(fn follower, id ->
      send(follower, {:runner_started, id, 42})
      send(follower, {:runner_data, id, 1, 0, "triaged\n"})
      send(follower, {:runner_data, id, 1, 0, "triaged\ndone"})
      send(follower, {:runner_data, id, 1, 8, "done"})
      send(follower, {:runner_exit, id, %{code: 0, oom: false, out: 12, err: 0}})
    end)

    assert {:ok, "triaged\ndone"} =
             Tools.run_agent(role, ["-p", "Triage it."],
               env: %{"RAIL_MCP_TOKEN" => "pass-token", "FOO" => "bar"},
               cd: dir,
               timeout: 60_000
             )

    assert_received {:created,
                     %{
                       "spec" => %{
                         "containers" => [
                           %{"image" => "registry.test/app:1", "volumeMounts" => [%{"mountPath" => ^dir} | _rest]}
                         ],
                         "volumes" => [%{"emptyDir" => %{"medium" => "Memory"}} | _state]
                       }
                     }}

    assert_received {:pass_sandbox, %Sandbox{kind: :pass, backend_id: backend_id} = sandbox}
    assert backend_id == backend.id
    assert sandbox.mcp_token_hash == :crypto.hash(:sha256, "pass-token")

    assert_received {:exec, exec}
    assert %{"argv" => ["timeout", "-k", "5", "60", "claude", "-p", "Triage it."], "cwd" => ^dir} = exec
    assert %{"claude" => true, "stderr" => "merge", "env" => run_env} = exec
    assert %{"CLAUDE_CONFIG_DIR" => "/tmp/rail-claude", "RAIL_MCP_TOKEN" => "pass-token", "FOO" => "bar"} = run_env
    sent = Map.new(exec["files"], &{&1["path"], Base.decode64!(&1["data"])})
    assert sent[Path.join(dir, "thread.md")] == "the thread"
    assert sent[Path.join(dir, "images/1.png")] == "png"

    assert %{"projects" => %{^dir => _trusted, "/workspace" => _too}} =
             Jason.decode!(sent[Path.join(Backend.sandbox_config_dir(), ".claude.json")])

    assert_receive {:runner_got, {:ack_proc, _id, 1, 12}}
    assert_receive {:runner_got, {:done, _id}}
    assert_received {:deleted, "p-pass"}
    assert %Sandbox{status: :ended, container_id: nil} = Repo.reload!(sandbox)
  end

  test "a pass that reads the code works in its image's checkout as it is, sending nothing in", %{role: role} do
    stub_pass_pod(fn follower, id -> send(follower, {:runner_exit, id, %{code: 0, oom: false, out: 0, err: 0}}) end)

    assert {:ok, ""} = Tools.run_agent(role, [], cd: "/workspace")
    assert_received {:created, %{"spec" => %{"volumes" => [%{"name" => "state"}, %{"name" => "shm"}]}}}
    assert_received {:exec, %{"cwd" => "/workspace", "argv" => [_script], "files" => [_claude_config]}}
    assert_received {:pass_sandbox, %Sandbox{mcp_token_hash: nil}}
  end

  test "a non-zero exit is an error with what it wrote", %{dir: dir, role: role} do
    stub_pass_pod(fn follower, id ->
      send(follower, {:runner_data, id, 1, 0, "broke\n"})
      send(follower, {:runner_exit, id, %{code: 3, oom: false, out: 6, err: 0}})
    end)

    assert {:error, {:exit, 3, "broke\n"}} = Tools.run_agent(role, ["fail"], cd: dir, timeout: 5_000)
  end

  test "a sign-in Claude refuses signs the account out once, so nothing more is started on it", %{
    backend: backend,
    dir: dir,
    role: role
  } do
    refused = ~s({"type":"result","is_error":true,"error":"authentication_failed","result":"Invalid bearer token"}\n)

    stub_pass_pod(fn follower, id ->
      send(follower, {:runner_data, id, 1, 0, refused})
      send(follower, {:runner_exit, id, %{code: 1, oom: false, out: byte_size(refused), err: 0}})
    end)

    assert {:error, {:exit, 1, output}} = Tools.run_agent(role, ["refused"], cd: dir, timeout: 5_000)
    assert Tools.agent_failure_reason(output) =~ "Invalid bearer token. Sign the backend in again"

    assert %Backend{status: :signed_out, session_lost_at: %DateTime{} = lost_at, unavailable_reason: reason} =
             Repo.get!(Backend, backend.id)

    assert reason =~ "Claude refused this backend's sign-in."

    Backend |> Repo.get!(backend.id) |> Backend.usage_changeset(%{name: :claude, status: :ready}) |> Repo.update!()
    assert {:error, {:exit, 1, _output}} = Tools.run_agent(role, ["refused"], cd: dir, timeout: 5_000)
    assert %Backend{session_lost_at: ^lost_at} = Repo.get!(Backend, backend.id)
  end

  test "a pass that outruns its timeout is killed, and its pod still goes", %{dir: dir, role: role} do
    stub_pass_pod(fn _follower, _id -> :ok end)

    assert {:error, :timeout} = Tools.run_agent(role, [], cd: dir, timeout: 50)
    assert_receive {:runner_got, {:signal, _id, "KILL"}}
    assert_received {:deleted, "p-pass"}
  end

  test "a runner that is lost or fails is an error, and its pod still goes", %{dir: dir, role: role} do
    for {message, said} <- [
          {&{:runner_down, &1}, "The pass's sandbox lost its connection to Rail"},
          {&{:runner_failed, &1, "Could not start it"}, "Could not start it"}
        ] do
      stub_pass_pod(fn follower, id -> send(follower, message.(id)) end)
      assert {:error, ^said} = Tools.run_agent(role, [], cd: dir)
      assert_receive {:deleted, "p-pass"}
    end
  end

  test "a pod whose runner never connects is given up on, and goes", %{dir: dir, role: role} do
    stub(Rail, :pass_ready_ms, fn -> 300 end)
    stub_pass_pod(nil)

    assert {:error, "The pass's pod did not connect in time"} = Tools.run_agent(role, [], cd: dir)
    assert_received {:deleted, "p-pass"}
  end

  test "a pod that fails before its runner connects is given up on at once, saying why, and goes", %{
    dir: dir,
    role: role
  } do
    Req.Test.stub(Kube, fn conn ->
      case conn.method do
        "POST" ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "p-pass"}})

        "GET" ->
          runner = %{"name" => "runner", "state" => %{"terminated" => %{"exitCode" => 1, "message" => "chmod: denied\n"}}}
          Req.Test.json(conn, %{"status" => %{"phase" => "Failed", "containerStatuses" => [runner]}})

        "DELETE" ->
          send(self(), :deleted)
          Req.Test.json(conn, %{})
      end
    end)

    assert {:error, "The pass's pod failed: runner: chmod: denied"} = Tools.run_agent(role, [], cd: dir)
  end

  test "a pass that hands its result in gets a token for it, good while it waits on the pass", %{dir: dir, role: role} do
    result_path = Path.join(dir, "result.json")
    stub_pass_pod(fn follower, id -> send(follower, {:runner_exit, id, %{code: 0, oom: false, out: 0, err: 0}}) end)

    assert {:ok, ""} = Tools.run_agent(role, [], cd: dir, result_path: result_path)
    assert_received {:exec, %{"env" => %{"RAIL_MCP_TOKEN" => token}}}
    assert_received {:pass_sandbox, %Sandbox{mcp_token_hash: hash}}
    assert hash == :crypto.hash(:sha256, token)

    assert {:ok, %RunContext{result_path: ^result_path, os_process: nil}} =
             Rail.Mcp.authenticate_run_token(token)
  end

  test "runs on the account a new conversation would, skipping one used up", %{
    account: account,
    backend: backend,
    dir: dir,
    role: role
  } do
    Repo.delete!(backend)
    in_a_day = DateTime.shift(DateTime.utc_now(), day: 1)
    _used_up = account.(role.model, [{"Weekly", 0.0, in_a_day}], %{label: "work"})
    %Backend{id: roomy_id} = account.(role.model, [{"Weekly", 80.0, in_a_day}], %{label: "personal"})
    stub_pass_pod(fn follower, id -> send(follower, {:runner_exit, id, %{code: 0, oom: false, out: 0, err: 0}}) end)

    assert {:ok, ""} = Tools.run_agent(role, [], cd: dir, timeout: 5_000)
    assert_received {:pass_sandbox, %Sandbox{backend_id: ^roomy_id}}
  end

  test "a pass that hits its account's usage limit runs again on an account with usage left, on the same token", %{
    account: account,
    backend: backend,
    dir: dir,
    limited: limited,
    resets_at: resets_at,
    role: role
  } do
    Repo.delete!(backend)
    %Backend{id: roomy_id} = account.(role.model, [{"Weekly", 90.0, nil}], %{label: "roomy"})
    %Backend{id: spare_id} = account.(role.model, [{"Weekly", 40.0, nil}], %{label: "spare"})

    stub_pass_pod(fn follower, id ->
      case Repo.get!(Sandbox, id) do
        %Sandbox{backend_id: ^spare_id} ->
          send(follower, {:runner_data, id, 1, 0, "done"})
          send(follower, {:runner_exit, id, %{code: 0, oom: false, out: 4, err: 0}})

        %Sandbox{} ->
          send(follower, {:runner_data, id, 1, 0, limited})
          send(follower, {:runner_exit, id, %{code: 1, oom: false, out: byte_size(limited), err: 0}})
      end
    end)

    result_path = Path.join(dir, "result.json")
    assert {:ok, "done"} = Tools.run_agent(role, [], cd: dir, result_path: result_path, timeout: 5_000)

    assert_received {:exec, %{"env" => %{"RAIL_MCP_TOKEN" => token}}}
    assert_received {:exec, %{"env" => %{"RAIL_MCP_TOKEN" => ^token}}}
    assert {:ok, %RunContext{result_path: ^result_path}} = Rail.Mcp.authenticate_run_token(token)

    assert [%Sandbox{backend_id: ^roomy_id}, %Sandbox{backend_id: ^spare_id}] =
             Repo.all(from s in Sandbox, where: s.kind == :pass, order_by: [asc: s.started_at, asc: s.id])

    assert %{used_up: [_session], resets_at: ^resets_at} =
             Backend.calculate_standing(Repo.get!(Backend, roomy_id), role.model, DateTime.utc_now())
  end

  test "a pass that hits the usage limit of every account waits for the earliest reset", %{
    dir: dir,
    limited: limited,
    resets_at: resets_at,
    role: role
  } do
    stub_pass_pod(fn follower, id ->
      send(follower, {:runner_data, id, 1, 0, limited})
      send(follower, {:runner_exit, id, %{code: 1, oom: false, out: byte_size(limited), err: 0}})
    end)

    assert {:error, {:waiting_for_usage, ^resets_at}} = Tools.run_agent(role, [], cd: dir, timeout: 5_000)
    assert_received {:exec, _once}
    refute_received {:exec, _again}
  end

  test "a pass whose limit already reset by the CLI's word is not run on that account again, but waits a while", %{
    dir: dir,
    role: role
  } do
    passed = DateTime.utc_now() |> DateTime.shift(minute: -1) |> DateTime.to_unix()
    info = %{"status" => "rejected", "rateLimitType" => "five_hour", "resetsAt" => passed}

    limited =
      Enum.map_join(
        [
          %{"type" => "rate_limit_event", "rate_limit_info" => info},
          %{"type" => "result", "subtype" => "success", "is_error" => true, "api_error" => "usage_limit_reached"}
        ],
        &(Jason.encode!(&1) <> "\n")
      )

    stub_pass_pod(fn follower, id ->
      send(follower, {:runner_data, id, 1, 0, limited})
      send(follower, {:runner_exit, id, %{code: 1, oom: false, out: byte_size(limited), err: 0}})
    end)

    assert {:error, {:waiting_for_usage, at}} = Tools.run_agent(role, [], cd: dir, timeout: 5_000)
    assert_in_delta DateTime.diff(at, DateTime.utc_now()), 5 * 60, 5
    assert_received {:exec, _once}
    refute_received {:exec, _again}
  end

  test "a folder that is not there fails before any pod is made", %{dir: dir, role: role} do
    missing = Path.join(dir, "missing")
    assert {:error, {:bad_cwd, ^missing}} = Tools.run_agent(role, [], cd: missing)
  end

  test "a project with no sandbox image runs no pass, and says where to set one", %{
    dir: dir,
    project: project,
    role: role
  } do
    Repo.update!(Ecto.Changeset.change(Repo.reload!(project), sandbox_image: nil))

    assert {:error, "Test Project has no sandbox image, so no pass can run for it. Set one under Settings › Projects."} =
             Tools.run_agent(role, [], cd: dir)
  end

  test "a pod the cluster refuses is an error, and its sandbox ends", %{dir: dir, role: role} do
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "no"})))

    assert {:error, {:kube_api_error, 403, _body}} = Tools.run_agent(role, [], cd: dir)
    assert %Sandbox{status: :ended, container_id: nil} = Repo.one!(from s in Sandbox, where: s.kind == :pass)
  end

  test "runs nothing when the only account offering the model is signed out", %{backend: backend, dir: dir, role: role} do
    backend |> Backend.usage_changeset(%{name: :claude, status: :signed_out}) |> Repo.update!()

    assert {:error, :backend_signed_out} = Tools.run_agent(role, [], cd: dir, timeout: 5_000)
  end

  test "waits for the earliest reset when every account is used up, and runs nothing", %{
    account: account,
    backend: backend,
    dir: dir,
    role: role
  } do
    soon = DateTime.utc_now() |> DateTime.shift(hour: 2) |> DateTime.truncate(:second)
    later = DateTime.utc_now() |> DateTime.shift(day: 3) |> DateTime.truncate(:second)
    Repo.delete!(backend)
    _first = account.(role.model, [{"Weekly", 0.0, later}], %{})
    _second = role.model |> account.([], %{}) |> Backend.used_up_changeset("five_hour", soon) |> Repo.update!()

    assert {:error, {:waiting_for_usage, ^soon}} = Tools.run_agent(role, [], cd: dir, timeout: 5_000)
  end

  test "an account used up with no reset reported is looked at again after the next usage refresh", %{
    account: account,
    backend: backend,
    dir: dir,
    role: role
  } do
    Repo.delete!(backend)
    _spent = account.(role.model, [{"Weekly", 0.0, nil}], %{})

    assert {:error, {:waiting_for_usage, at}} = Tools.run_agent(role, [], cd: dir, timeout: 5_000)
    assert_in_delta DateTime.diff(at, DateTime.utc_now()), 5 * 60, 5
  end

  test "names the model when no account that can run it offers it", %{account: account, dir: dir, role: role} do
    _unconfigured = account.("claude-elsewhere", [], %{status: :not_configured})

    assert {:error, "No signed-in account offers claude-elsewhere. " <> _how} =
             Tools.run_agent(%{role | model: "claude-elsewhere"}, [], cd: dir, timeout: 5_000)
  end

  test "runs nothing while dispatch is off", %{dir: dir, role: role} do
    previous = Application.get_env(:rail, :no_dispatch)
    Application.put_env(:rail, :no_dispatch, true)
    on_exit(fn -> Application.put_env(:rail, :no_dispatch, previous) end)

    assert {:error, :dispatch_disabled} = Tools.run_agent(role, [], cd: dir, timeout: 5_000)
  end
end
