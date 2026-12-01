defmodule Rail.Tools.Utils.AdmitSandboxesTest do
  # Placement across hosts. Rail's own host has 2 CPUs for sandboxes: 4, less the shared browser's 2.
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Clients.Docker
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.Sandbox
  alias Rail.Tools.Schemas.SandboxHost

  @gib 1024 ** 3

  setup do
    test_pid = self()
    # The project's clone is a plain folder; its default branch asks for no containers beside a sandbox.
    stub(Rail.Git, :list_default_branch_files, fn _project, ".rail" -> {:ok, []} end)

    Req.Test.stub(Docker, fn conn ->
      case {conn.method, conn.request_path} do
        # A container beside a sandbox answers its check as soon as it is asked.
        {"DELETE", "/containers/rail-sbx_" <> _sidecar} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"POST", "/containers/" <> _id = path} when binary_part(path, byte_size(path) - 5, 5) == "/exec" ->
          Req.Test.json(conn, %{"Id" => "pg-ready"})

        {"POST", "/exec/pg-ready/start"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"GET", "/exec/pg-ready/json"} ->
          Req.Test.json(conn, %{"ExitCode" => 0})

        # A sandbox that has started before has its scratch folder's disk already.
        {"GET", "/volumes/" <> _name} ->
          Req.Test.json(conn, %{})

        {"GET", "/info"} ->
          Req.Test.json(conn, %{"NCPU" => 4, "MemTotal" => 16 * @gib, "Architecture" => "aarch64"})

        {"POST", "/volumes/create"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})

        {"POST", "/containers/create"} ->
          send(test_pid, :docker_created)
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"Id" => "c0ffee"})

        {"PUT", "/containers/c0ffee/archive"} ->
          Plug.Conn.send_resp(conn, 200, "")

        {"POST", "/containers/c0ffee/" <> _start_or_update} ->
          Plug.Conn.send_resp(conn, 204, "")

        {"GET", "/containers/c0ffee/json"} ->
          Req.Test.json(conn, %{"State" => %{"Running" => true}})
      end
    end)

    stub(Rail, :sandbox_runtime, fn -> :docker end)
    stub(Rail.Git, :sync_checkout, fn _task -> :ok end)

    tmp_dir = Path.join(System.tmp_dir!(), "admit_sandboxes_#{System.unique_integer([:positive])}")
    runner_dir = Path.join(tmp_dir, "runner")
    File.mkdir_p!(Path.join(runner_dir, "linux-arm64"))
    File.write!(Path.join([runner_dir, "linux-arm64", "rail-runner"]), "#!runner")
    on_exit(fn -> File.rm_rf(tmp_dir) end)
    stub(Rail, :runner_dir, fn -> runner_dir end)

    key = "ADM#{System.unique_integer([:positive])}"

    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Admit",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        clone_path: Path.join(tmp_dir, "clone")
      })

    {:ok, role} =
      Roles.create_role(system_scope(), project, %{
        stage: :engineer,
        cli: :claude,
        name: "Engineer",
        model: "claude-admit",
        reserved_cpus: 1,
        system_prompt: "Build it."
      })

    runs =
      for n <- 1..4 do
        issue =
          %Issue{}
          |> Issue.changeset(%{project_id: project.id, identifier: "#{key}-#{n}", title: "Admit #{n}", state: :todo})
          |> Repo.insert!()

        task =
          %Task{}
          |> Task.changeset(
            %{
              issue_id: issue.id,
              stage: :engineer,
              worktree_name: "admit-#{n}",
              worktree_path: Path.join(tmp_dir, "admit-#{n}"),
              scratch_path: Path.join(tmp_dir, "scratch-#{n}")
            },
            project.id
          )
          |> Repo.insert!()

        {:ok, run} =
          Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

        run
      end

    {mac, _token} = mac_host(%{"name" => "dishbooks-mac-mini"})

    mac =
      mac
      |> SandboxHost.connection_changeset(%{reported: %{"cpus" => 6, "memory_gb" => 12, "slots" => 1}})
      |> Repo.update!()

    replies = %{"create" => fn %{sandbox: id} -> {:ok, %{"user" => "rail-#{id}", "home" => "/Users/#{id}"}} end}

    %{mac: mac, replies: replies, runs: runs}
  end

  test "a command that does not fit on Rail's own host goes to a Mac that offers its platform and has room", %{
    mac: %SandboxHost{id: mac_id} = mac,
    replies: replies,
    runs: [run | _rest]
  } do
    connect_host(mac.id, self(), replies)
    # The project's containers run in the Mac's Docker, which rail-host starts before the runner.
    stub(Rail.Git, :list_default_branch_files, fn _project, ".rail" -> {:ok, [".rail/sandbox.yml"]} end)

    stub(Rail.Git, :read_default_branch_file, fn _project, ".rail/sandbox.yml" ->
      {:ok, File.read!(".rail/sandbox.yml")}
    end)

    assert {:ok, %OsProcess{status: :running, sandbox_id: sandbox_id, container_id: nil}} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)

    worktree_path = Repo.preload(run, :task).task.worktree_path
    assert_received {:host_call, "create", %{sandbox: ^sandbox_id, path: ^worktree_path}}

    assert_received {:host_call, "start",
                     %{
                       sandbox: ^sandbox_id,
                       token: token,
                       env: %{},
                       containers: [%{name: "postgres", ports: [5432], ready: ["pg_isready" | _check]}],
                       ready_ms: 60_000
                     }}

    refute_received :docker_created

    home = "/Users/#{sandbox_id}"

    assert %Sandbox{engine: :mac, host_id: ^mac_id, platform: :web, status: :starting, volume: ^home} =
             sandbox = Repo.get!(Sandbox, sandbox_id)

    assert sandbox.token_hash == :crypto.hash(:sha256, token)

    # The task's next command goes back to the Mac, to the sandbox it already has.
    assert {:ok, %OsProcess{sandbox_id: ^sandbox_id}} =
             Tools.start_command_process(run, :ci, "mix test", reserved_cpus: 1)

    refute_received {:host_call, "create", _params}

    assert [%{host: nil, reserved_cpus: 0}, %{host: %SandboxHost{id: ^mac_id}, reserved_cpus: 5, live: [_one]}] =
             Tools.list_sandbox_hosts()
  end

  test "Rail's own host comes first while a command fits there", %{mac: mac, replies: replies, runs: [run | _rest]} do
    connect_host(mac.id, self(), replies)

    assert {:ok, %OsProcess{sandbox_id: sandbox_id, container_id: "c0ffee"}} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 2)

    assert %Sandbox{engine: :docker, host_id: nil} = Repo.get!(Sandbox, sandbox_id)
    refute_received {:host_call, _method, _params}
  end

  test "a command waits for a Mac that is not connected, which it could still fit on once it is", %{
    mac: mac,
    replies: replies,
    runs: [run | _rest]
  } do
    assert {:ok, %OsProcess{status: :waiting_for_resources} = waiting} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)

    connect_host(mac.id, self(), replies)
    Tools.Boot.reconcile()
    assert %OsProcess{status: :running} = Repo.reload!(waiting)
  end

  test "a Mac that offers none of the platform takes nothing", %{mac: mac, replies: replies, runs: [run | _rest]} do
    {:ok, _mac} = Tools.update_sandbox_host(system_scope(), mac, %{"platforms" => ["ios", "android"]})
    connect_host(mac.id, self(), replies)

    assert {:error, "It needs 4 CPUs, and no host it could run on has more than 2 CPUs to reserve" <> _rest} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)

    refute_received {:host_call, _method, _params}
  end

  test "a command more than any host it could run on can hold is refused", %{
    mac: mac,
    replies: replies,
    runs: [run | _rest]
  } do
    connect_host(mac.id, self(), replies)

    assert {:error, "It needs 8 CPUs, and no host it could run on has more than 6 CPUs to reserve" <> _rest} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 8)
  end

  test "a full Mac gives up an idle sandbox's slot, telling its rail-host to stop it", %{
    mac: mac,
    replies: replies,
    runs: [one, two | _rest]
  } do
    connect_host(mac.id, self(), replies)

    %Sandbox{id: idle_id} =
      idle = Repo.insert!(%Sandbox{task_id: one.task_id, host_id: mac.id, engine: :mac, status: :running})

    assert {:ok, %OsProcess{status: :running}} = Tools.start_command_process(two, :setup, "./setup.sh", reserved_cpus: 4)

    assert_received {:host_call, "stop", %{sandbox: ^idle_id, grace_ms: 10_000}}
    assert %Sandbox{status: :stopped} = Repo.reload!(idle)
  end

  test "an older command waiting for a host holds a younger one off it, but not off a host it cannot use", %{
    mac: mac,
    replies: replies,
    runs: [one, two, three, four]
  } do
    connect_host(mac.id, self(), replies)

    # The Mac's one slot is taken by a command still running.
    assert {:ok, %OsProcess{status: :running}} = Tools.start_command_process(one, :setup, "./setup.sh", reserved_cpus: 4)

    # The second task's sandbox is on the Mac, so it waits for the Mac alone, and Rail's host is still open.
    Repo.insert!(%Sandbox{task_id: two.task_id, host_id: mac.id, engine: :mac, status: :stopped})

    assert {:ok, %OsProcess{status: :waiting_for_resources}} =
             Tools.start_command_process(two, :setup, "./setup.sh", reserved_cpus: 1)

    assert {:ok, %OsProcess{status: :running, container_id: "c0ffee"}} =
             Tools.start_command_process(three, :setup, "./setup.sh", reserved_cpus: 1)

    # A command that could use either host, waiting for both, holds a younger one off Rail's host too.
    assert {:ok, %OsProcess{status: :waiting_for_resources}} =
             Tools.start_command_process(four, :setup, "./setup.sh", reserved_cpus: 4)

    assert {:ok, %OsProcess{status: :waiting_for_resources}} =
             Tools.start_command_process(four, :ci, "mix test", reserved_cpus: 1)
  end

  test "a sandbox whose host was removed is ended, and the task gets a new one where there is room", %{
    mac: mac,
    runs: [run | _rest]
  } do
    gone = Repo.insert!(%Sandbox{task_id: run.task_id, host_id: mac.id, engine: :mac, status: :stopped})
    {:ok, _removed} = Tools.remove_sandbox_host(system_scope(), mac)

    assert {:ok, %OsProcess{sandbox_id: sandbox_id}} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 1)

    assert sandbox_id != gone.id
    assert %Sandbox{status: :ended} = Repo.reload!(gone)
    assert %Sandbox{engine: :docker, host_id: nil} = Repo.get!(Sandbox, sandbox_id)
  end

  test "a Mac that cannot make the sandbox's user starts nothing, and says why", %{mac: mac, runs: [run | _rest]} do
    connect_host(mac.id, self(), %{"create" => {:error, "the disk is full"}})

    assert {:error, "the disk is full"} = Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4)
  end

  test "a Mac with one slot takes one new sandbox in a pass, however many are waiting for it", %{
    mac: mac,
    replies: replies,
    runs: [one, two | _rest]
  } do
    assert {:ok, %OsProcess{status: :waiting_for_resources} = first} =
             Tools.start_command_process(one, :setup, "./setup.sh", reserved_cpus: 3)

    assert {:ok, %OsProcess{status: :waiting_for_resources} = second} =
             Tools.start_command_process(two, :setup, "./setup.sh", reserved_cpus: 3)

    connect_host(mac.id, self(), replies)
    Tools.Boot.reconcile()

    assert %OsProcess{status: :running} = Repo.reload!(first)
    assert %OsProcess{status: :waiting_for_resources} = Repo.reload!(second)
  end

  test "a command reserving more memory than any host it could run on has is refused", %{
    mac: mac,
    replies: replies,
    runs: [run | _rest]
  } do
    connect_host(mac.id, self(), replies)

    assert {:error, "It needs 64 GB of memory, and no host it could run on has more than " <> _rest} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 1, reserved_memory_gb: 64)
  end

  test "memory a running command reserves on a host holds a command that needs more off it", %{
    mac: mac,
    replies: replies,
    runs: [one, two | _rest]
  } do
    {:ok, _mac} =
      mac
      |> SandboxHost.connection_changeset(%{reported: %{"cpus" => 6, "memory_gb" => 12, "slots" => 2}})
      |> Repo.update()

    connect_host(mac.id, self(), replies)

    assert {:ok, %OsProcess{status: :running, reserved_memory_gb: 10}} =
             Tools.start_command_process(one, :setup, "./setup.sh", reserved_cpus: 3, reserved_memory_gb: 10)

    assert {:ok, %OsProcess{status: :waiting_for_resources}} =
             Tools.start_command_process(two, :setup, "./setup.sh", reserved_cpus: 3, reserved_memory_gb: 4)

    assert [_rail, %{reserved_memory_gb: 10, memory_gb: 12}] = Tools.list_sandbox_hosts()
  end

  test "a host that does not say its memory is not held to a command's", %{
    mac: mac,
    replies: replies,
    runs: [run | _rest]
  } do
    {:ok, _mac} =
      mac |> SandboxHost.connection_changeset(%{reported: %{"cpus" => 6, "slots" => 1}}) |> Repo.update()

    connect_host(mac.id, self(), replies)

    assert {:ok, %OsProcess{status: :running, container_id: nil}} =
             Tools.start_command_process(run, :setup, "./setup.sh", reserved_cpus: 4, reserved_memory_gb: 8)
  end

  test "a task gets a sandbox per host its platforms need: iOS's on the Mac, started with iOS's env", %{
    mac: %SandboxHost{id: mac_id} = mac,
    replies: replies,
    runs: [run | _rest]
  } do
    project = Repo.preload(run, task: :project).task.project
    env = %{"DEVELOPER_DIR" => "/Applications/Xcode.app/Contents/Developer"}

    {:ok, _project} =
      Projects.update_project(system_scope(), project, %{platform_settings: [%{platform: :ios, env: env}]})

    connect_host(mac.id, self(), replies)

    assert {:ok, %OsProcess{sandbox_id: web_id, container_id: "c0ffee"}} =
             Tools.start_command_process(run, :ci, "mix test", reserved_cpus: 1)

    assert {:ok, %OsProcess{sandbox_id: ios_id, platform: :ios}} =
             Tools.start_command_process(run, :ci, "xcodebuild test", reserved_cpus: 1, platform: :ios)

    assert ios_id != web_id
    assert_received {:host_call, "start", %{sandbox: ^ios_id, env: ^env}}
    assert %Sandbox{engine: :mac, host_id: ^mac_id, platform: :ios} = Repo.get!(Sandbox, ios_id)

    # Android runs in the sandbox the Mac already has for the task.
    assert {:ok, %OsProcess{sandbox_id: ^ios_id}} =
             Tools.start_command_process(run, :ci, "gradle test", reserved_cpus: 1, platform: :android)

    # Rail's own host runs web alone.
    assert Sandbox.hosts?(Repo.get!(Sandbox, web_id), :web)
    refute Sandbox.hosts?(Repo.get!(Sandbox, web_id), :ios)
  end
end
