defmodule Rail.Tools.Actions.RunAgentTest do
  # Dispatch is switched off application-wide in one test, so nothing may run beside it.
  use Rail.DataCase, async: false

  alias Rail.Repo
  alias Rail.Roles.Schemas.Role
  alias Rail.Tools
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.Schemas.Backend
  alias Rail.Tools.Schemas.Sandbox

  setup %{project: project} do
    dir = Path.join(System.tmp_dir!(), "run_agent_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    script = Path.join(dir, "agent")

    File.write!(script, ~S"""
    #!/bin/sh
    case "$1" in
      fail) echo "broke"; exit 3 ;;
      refused) echo '{"type":"result","is_error":true,"error":"authentication_failed","result":"Invalid bearer token"}'; exit 1 ;;
      hang) sleep 5 ;;
      *) echo "$CLAUDE_CONFIG_DIR|$RAIL_MCP_TOKEN|$(pwd)" ;;
    esac
    """)

    File.chmod!(script, 0o755)

    model = "claude-run-agent-#{System.unique_integer([:positive])}"
    {:ok, triage} = Rail.Roles.get_role(project_id: project.id, stage: :triage)
    role = %{triage | name: "Triage", cli: :claude, model: model}

    # A signed-in account running the script, offering `offered`, its windows `{label, percent left, resets_at}`.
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

    %{account: account, backend: account.(model, [], %{}), dir: dir, role: role, script: script}
  end

  # No Docker request is stubbed here, so one made under the local runtime would fail the test.
  test "runs the agent in the directory given, with the caller's env over the account's", %{
    backend: backend,
    dir: dir,
    role: role
  } do
    config_dir = Backend.config_dir(backend)

    assert {:ok, output} = Tools.run_agent(role, [], env: %{"RAIL_MCP_TOKEN" => "tok"}, cd: dir, timeout: 5_000)
    # `pwd` prints the physical path, which on macOS puts /private ahead of $TMPDIR.
    {physical_dir, 0} = System.cmd("pwd", ["-P"], cd: dir, env: %{})
    assert String.trim(output) == "#{config_dir}|tok|#{String.trim(physical_dir)}"

    assert {:ok, overridden} =
             Tools.run_agent(role, [], env: %{"CLAUDE_CONFIG_DIR" => "mine"}, cd: dir, timeout: 5_000)

    assert overridden =~ "mine|"
  end

  test "a non-zero exit, or no agent to run, is an error", %{backend: backend, dir: dir, role: role} do
    assert {:error, {:exit, 3, "broke\n"}} = Tools.run_agent(role, ["fail"], cd: dir, timeout: 5_000)

    {:ok, _missing} = Tools.update_backend(system_scope(), backend, %{executable_path: Path.join(dir, "no-such-agent")})
    assert {:error, %ErlangError{original: :enoent}} = Tools.run_agent(role, [], cd: dir, timeout: 5_000)
  end

  test "runs nothing when the only account offering the model is signed out", %{backend: backend, dir: dir, role: role} do
    backend |> Backend.usage_changeset(%{name: :claude, status: :signed_out}) |> Repo.update!()
    reject(&Tools.run/3)

    assert {:error, :backend_signed_out} = Tools.run_agent(role, [], cd: dir, timeout: 5_000)
  end

  test "a sign-in Claude refuses signs the account out once, so nothing more is started on it", %{
    backend: backend,
    dir: dir,
    role: role
  } do
    assert {:error, {:exit, 1, output}} = Tools.run_agent(role, ["refused"], cd: dir, timeout: 5_000)
    assert Tools.agent_failure_reason(output) =~ "Invalid bearer token. Sign the backend in again"

    assert %Backend{status: :signed_out, session_lost_at: %DateTime{} = lost_at, unavailable_reason: reason} =
             Repo.get!(Backend, backend.id)

    assert reason =~ "Claude refused this backend's sign-in."

    # A pass that started before the refusal was recorded changes nothing when it is refused too.
    Backend |> Repo.get!(backend.id) |> Backend.usage_changeset(%{name: :claude, status: :ready}) |> Repo.update!()
    assert {:error, {:exit, 1, _output}} = Tools.run_agent(role, ["refused"], cd: dir, timeout: 5_000)
    assert %Backend{session_lost_at: ^lost_at} = Repo.get!(Backend, backend.id)
  end

  test "an agent still running at the timeout is stopped", %{dir: dir, role: role} do
    assert {:error, :timeout} = Tools.run_agent(role, ["hang"], cd: dir, timeout: 100)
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
    roomy = account.(role.model, [{"Weekly", 80.0, in_a_day}], %{label: "personal"})

    assert {:ok, output} = Tools.run_agent(role, [], cd: dir, timeout: 5_000)
    assert output =~ Backend.config_dir(roomy)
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
    _second = account.(role.model, [{"Session", 0.0, soon}], %{})

    reject(&Tools.run/3)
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

  describe "under Docker" do
    setup %{dir: dir} do
      stub(Rail, :sandbox_runtime, fn -> :docker end)
      scratch = Path.join(dir, "scratch")
      checkout = Path.join(dir, "checkout")
      Enum.each([scratch, checkout], &File.mkdir_p!/1)
      File.write!(Path.join(scratch, "thread.md"), "the thread")
      File.mkdir_p!(Path.join(scratch, "images"))
      File.write!(Path.join(scratch, "images/1.png"), "png")

      runner = Path.join(dir, "runner")
      File.mkdir_p!(Path.join(runner, "linux-arm64"))
      File.write!(Path.join([runner, "linux-arm64", "rail-runner"]), "#!runner")
      stub(Rail, :runner_dir, fn -> runner end)
      assert Rail.pass_ready_ms() == 60_000
      stub(Rail, :pass_ready_ms, fn -> 2_000 end)

      %{checkout: checkout, scratch: scratch}
    end

    test "runs in a sandbox of its own that binds nothing and holds no login, the pass's folders sent in as files", %{
      backend: backend,
      checkout: checkout,
      role: role,
      scratch: scratch,
      script: script
    } do
      stub_pass_docker(fn follower, id ->
        send(follower, {:runner_started, id, 42})
        send(follower, {:runner_data, id, 1, 0, "triaged\n"})
        # Sent again after a reconnect, with more: only what lies past what was taken counts.
        send(follower, {:runner_data, id, 1, 0, "triaged\ndone"})
        send(follower, {:runner_data, id, 1, 8, "done"})
        send(follower, {:runner_exit, id, %{code: 0, oom: false, out: 12, err: 0}})
      end)

      assert {:ok, "triaged\ndone"} =
               Tools.run_agent(role, ["-p", "Triage it."],
                 env: %{"RAIL_MCP_TOKEN" => "pass-token"},
                 cd: scratch,
                 read_only_mounts: [checkout],
                 timeout: 60_000
               )

      assert_received {:created, "name=rail-agent-pass" <> _id, body}
      assert %{"Entrypoint" => ["/opt/rail/rail-runner"], "User" => "0:0", "Env" => env} = body
      assert "RAIL_SANDBOX_URL=ws://localhost:4000/sandbox/socket" in env
      refute Map.has_key?(body["HostConfig"], "Binds")
      assert body["HostConfig"]["Tmpfs"] == %{scratch => "uid=1000,gid=1000,mode=0700"}

      assert_received {:pass_sandbox, %Sandbox{kind: :pass, checkout_path: ^checkout, backend_id: backend_id} = sandbox}
      assert backend_id == backend.id
      assert sandbox.mcp_token_hash == :crypto.hash(:sha256, "pass-token")

      assert_received {:exec, exec}
      assert %{"argv" => ["timeout", "-k", "5", "60", ^script, "-p", "Triage it."], "cwd" => ^scratch} = exec
      assert %{"claude" => true, "stderr" => "merge", "env" => run_env} = exec
      assert run_env["CLAUDE_CONFIG_DIR"] == Backend.sandbox_config_dir()
      assert run_env["RAIL_MCP_TOKEN"] == "pass-token"
      refute Map.has_key?(run_env, "RAIL_MCP_URL")
      sent = Map.new(exec["files"], &{&1["path"], Base.decode64!(&1["data"])})
      assert sent[Path.join(scratch, "thread.md")] == "the thread"
      assert sent[Path.join(scratch, "images/1.png")] == "png"

      assert %{"projects" => %{^scratch => _trusted, ^checkout => _too}} =
               Jason.decode!(sent[Path.join(Backend.sandbox_config_dir(), ".claude.json")])

      assert_receive {:runner_got, {:ack_proc, _id, 1, 12}}
      assert_receive {:runner_got, {:done, _id}}
      assert_received {:removed, "c-pass"}
      assert %Sandbox{status: :ended} = Repo.reload!(sandbox)
    end

    test "a pass that writes nothing of its own runs on a sandbox with no checkout", %{role: role, scratch: scratch} do
      stub_pass_docker(fn follower, id -> send(follower, {:runner_exit, id, %{code: 3, oom: false, out: 0, err: 0}}) end)

      assert {:error, {:exit, 3, ""}} = Tools.run_agent(role, [], cd: scratch)
      assert_received {:pass_sandbox, %Sandbox{checkout_path: nil, mcp_token_hash: nil}}
      assert_received {:exec, %{"argv" => [_script]}}
    end

    test "a pass that outruns its timeout is killed, and its sandbox still ends", %{role: role, scratch: scratch} do
      stub_pass_docker(fn _follower, _id -> :ok end)

      assert {:error, :timeout} = Tools.run_agent(role, [], cd: scratch, timeout: 50)
      assert_receive {:runner_got, {:signal, _id, "KILL"}}
      assert_received {:removed, "c-pass"}
    end

    test "a runner that is lost or fails is an error, and its sandbox still ends", %{role: role, scratch: scratch} do
      for {message, said} <- [
            {&{:runner_down, &1}, "The pass's sandbox lost its connection to Rail"},
            {&{:runner_failed, &1, "Could not check the task out"}, "Could not check the task out"}
          ] do
        stub_pass_docker(fn follower, id -> send(follower, message.(id)) end)
        assert {:error, ^said} = Tools.run_agent(role, [], cd: scratch)
        assert_received {:removed, "c-pass"}
      end
    end

    test "a sandbox whose runner never connects gives up, and ends", %{role: role, scratch: scratch} do
      stub(Rail, :pass_ready_ms, fn -> 300 end)
      stub_pass_docker(nil)

      assert {:error, "The pass's sandbox did not connect and check its checkout out in time"} =
               Tools.run_agent(role, [], cd: scratch)

      assert_received {:removed, "c-pass"}
    end

    test "a pass that hands its result in gets a token for it, good while it waits on the pass", %{
      role: role,
      scratch: scratch
    } do
      result_path = Path.join(scratch, "result.json")
      stub_pass_docker(fn follower, id -> send(follower, {:runner_exit, id, %{code: 0, oom: false, out: 0, err: 0}}) end)

      assert {:ok, ""} = Tools.run_agent(role, [], cd: scratch, result_path: result_path)
      assert_received {:exec, %{"env" => %{"RAIL_MCP_TOKEN" => token}}}
      assert_received {:pass_sandbox, %Sandbox{mcp_token_hash: hash}}
      assert hash == :crypto.hash(:sha256, token)

      assert {:ok, %Rail.Mcp.RunContext{result_path: ^result_path, os_process: nil}} =
               Rail.Mcp.authenticate_run_token(token)
    end

    test "a mount that is not there, or a runner Rail has not got, fails before any container is made", %{
      dir: dir,
      role: role,
      scratch: scratch
    } do
      missing = Path.join(dir, "missing")
      assert {:error, {:bad_cwd, ^missing}} = Tools.run_agent(role, [], cd: missing)

      Req.Test.stub(Docker, fn conn -> Req.Test.json(conn, %{"Architecture" => "riscv64"}) end)
      assert {:error, "/" <> _path} = Tools.run_agent(role, [], cd: scratch)
    end

    test "a container Docker will not create is an error, and its sandbox ends", %{role: role, scratch: scratch} do
      Req.Test.stub(Docker, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/info"} -> Req.Test.json(conn, %{"Architecture" => "aarch64"})
          {"POST", "/containers/create"} -> conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"message" => "no"})
        end
      end)

      assert {:error, {:docker_api_error, 500, _body}} = Tools.run_agent(role, [], cd: scratch)
      assert %Sandbox{status: :ended, container_id: nil} = Repo.one!(from s in Sandbox, where: s.kind == :pass)
    end
  end
end
