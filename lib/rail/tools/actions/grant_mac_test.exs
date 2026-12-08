defmodule Rail.Tools.Actions.GrantMacTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline
  alias Rail.Repo
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.HostRegistry
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.OsProcess
  alias Rail.Tools.Schemas.SandboxHost

  setup %{project: project} do
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :engineer)

    [task, other] =
      for n <- 1..2 do
        {:ok, issue} =
          Issues.create_issue(system_scope(), project, %{origin: :form, title: "Mac #{n}", description: "Simulator"})

        {:ok, task} = Pipeline.create_task(issue, :engineer)
        task
      end

    {:ok, run} =
      Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    os_process =
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: task.id,
        kind: :check,
        platform: :ios,
        stream_path: "/dev/null",
        status: :running,
        started_at: DateTime.utc_now()
      })

    {:ok, other_run} =
      Pipeline.create_run(%{task_id: other.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

    other_process =
      Repo.insert!(%OsProcess{
        run_id: other_run.id,
        task_id: other.id,
        kind: :check,
        platform: :ios,
        stream_path: "/dev/null",
        status: :running,
        started_at: DateTime.utc_now()
      })

    {host, _token} = mac_host()

    host =
      host
      |> SandboxHost.connection_changeset(%{reported: %{"ssh_host_key" => "ssh-ed25519 AAAAhostkey"}})
      |> Repo.update!()

    dir = Path.join(System.tmp_dir!(), "grant_mac_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    %{dir: dir, host: host, os_process: os_process, other_process: other_process, run: run, task: task}
  end

  test "lends a free Mac: the task's user there, and a key certified by Rail for that user alone until it ends", %{
    dir: dir,
    host: %SandboxHost{id: host_id},
    os_process: %OsProcess{id: os_process_id} = os_process,
    task: %{id: task_id, checkout_path: checkout, scratch_path: scratch, project_id: project_id}
  } do
    connect_host(host_id, self(), %{"create" => {:ok, %{"user" => "rail-task"}}})

    assert {:ok,
            %MacGrant{
              host_id: ^host_id,
              task_id: ^task_id,
              os_process_id: ^os_process_id,
              sandbox_id: ^task_id,
              mac_user: "rail-task",
              released_at: nil,
              id: grant_id,
              serial: serial,
              expires_at: expires_at
            }, files} = Tools.grant_mac(os_process)

    assert_received {:host_call, "create", %{sandbox: ^task_id, path: ^checkout, scratch: ^scratch, project: ^project_id}}

    assert DateTime.diff(expires_at, DateTime.utc_now(), :minute) in 119..120

    assert [
             %{path: "/tmp/rail-mac/key", mode: 0o600, data: "-----BEGIN OPENSSH PRIVATE KEY-----" <> _key},
             %{path: "/tmp/rail-mac/key-cert.pub", mode: 0o644, data: certificate},
             %{path: "/tmp/rail-mac/known_hosts", mode: 0o644, data: "mac ssh-ed25519 AAAAhostkey\n"},
             %{path: "/tmp/rail-mac/config", mode: 0o644, data: config}
           ] = files

    assert config =~ "User rail-task\n"
    assert config =~ "ProxyCommand rail-runner ssh-proxy\n"

    File.write!(Path.join(dir, "key-cert.pub"), certificate)
    {described, 0} = Tools.run("ssh-keygen", ["-L", "-f", Path.join(dir, "key-cert.pub")])
    File.write!(Path.join(dir, "ca.pub"), Tools.ssh_authority_public_key())
    {"256 SHA256:" <> ca, 0} = Tools.run("ssh-keygen", ["-l", "-f", Path.join(dir, "ca.pub")])
    [fingerprint | _rest] = String.split(ca, " ")

    assert described =~ "Signing CA: ED25519 SHA256:#{fingerprint}"
    assert described =~ ~s(Key ID: "#{grant_id}")
    assert described =~ "Serial: #{serial}"
    assert described =~ ~r/Principals: \n\s+rail-task\n/
  end

  test "lends a Mac for as long as asked, for the platform asked", %{host: host, os_process: os_process} do
    connect_host(host.id, self(), %{"create" => {:ok, %{"user" => "rail-task"}}})
    web = Repo.update!(OsProcess.changeset(os_process, %{platform: :web}))

    assert {:ok, %MacGrant{expires_at: expires_at}, _files} = Tools.grant_mac(web, platform: :android, minutes: 30)
    assert DateTime.diff(expires_at, DateTime.utc_now(), :minute) in 29..30
  end

  test "puts the key and config in the folder asked", %{host: host, os_process: os_process} do
    connect_host(host.id, self(), %{"create" => {:ok, %{"user" => "rail-task"}}})

    assert {:ok, _grant, files} = Tools.grant_mac(os_process, config_dir: "/tmp/rail-mac/proc_1")
    paths = Enum.map(files, & &1.path)

    assert paths == [
             "/tmp/rail-mac/proc_1/key",
             "/tmp/rail-mac/proc_1/key-cert.pub",
             "/tmp/rail-mac/proc_1/known_hosts",
             "/tmp/rail-mac/proc_1/config"
           ]

    assert %{data: config} = List.last(files)
    assert config =~ "IdentityFile /tmp/rail-mac/proc_1/key\n"
    assert config =~ "UserKnownHostsFile /tmp/rail-mac/proc_1/known_hosts\n"
  end

  test "lends none to a web process", %{os_process: os_process} do
    web = Repo.update!(OsProcess.changeset(os_process, %{platform: :web}))
    assert {:error, "Only an iOS or Android check takes a Mac."} = Tools.grant_mac(web)
  end

  test "is busy while every Mac with the platform is offline, lent to another task, or without it", %{
    host: host,
    os_process: os_process,
    other_process: other_process
  } do
    assert {:error, :busy} = Tools.grant_mac(os_process)

    connect_host(host.id, self(), %{"create" => {:ok, %{"user" => "rail-other"}}})
    assert {:ok, _grant, _files} = Tools.grant_mac(other_process)
    assert {:error, :busy} = Tools.grant_mac(os_process)

    :ok = Tools.release_mac(other_process)
    {:ok, _host} = Tools.update_sandbox_host(system_scope(), host, %{"platforms" => ["android"]})
    assert {:error, :busy} = Tools.grant_mac(os_process)
  end

  test "a task that holds a Mac keeps it for its next process, with a fresh key", %{
    host: %SandboxHost{id: host_id},
    os_process: os_process,
    run: run
  } do
    connect_host(host_id, self(), %{"create" => {:ok, %{"user" => "rail-task"}}})
    {:ok, %MacGrant{id: grant_id}, [%{data: first_key} | _files]} = Tools.grant_mac(os_process)

    %OsProcess{id: next_id} =
      next =
      Repo.insert!(%OsProcess{
        run_id: run.id,
        task_id: run.task_id,
        kind: :check,
        platform: :ios,
        stream_path: "/dev/null",
        status: :running,
        started_at: DateTime.utc_now()
      })

    assert {:ok, %MacGrant{id: ^grant_id, host_id: ^host_id, os_process_id: ^next_id}, [%{data: key} | _files]} =
             Tools.grant_mac(next)

    assert key != first_key
    assert_received {:host_call, "create", _params}
    assert_received {:host_call, "create", _params}
  end

  test "a grant past its certificate gives its Mac up", %{
    host: host,
    os_process: %OsProcess{task_id: task_id} = os_process,
    other_process: other_process
  } do
    connect_host(host.id, self(), %{"create" => {:ok, %{"user" => "rail-task"}}})
    {:ok, expired, _files} = Tools.grant_mac(other_process)
    Repo.update!(MacGrant.changeset(expired, %{expires_at: DateTime.shift(DateTime.utc_now(), second: -1)}))

    assert {:ok, %MacGrant{task_id: ^task_id}, _files} = Tools.grant_mac(os_process)
    assert %MacGrant{released_at: %DateTime{}} = Repo.reload!(expired)
  end

  test "a Mac that cannot make the task's user lends nothing, saying why", %{host: host, os_process: os_process} do
    connect_host(host.id, self(), %{
      "create" => fn %{sandbox: _task_id} -> {:error, "the disk is full"} end
    })

    assert {:error, "the disk is full"} = Tools.grant_mac(os_process)
    assert [%MacGrant{released_at: %DateTime{}}] = Repo.all(MacGrant)
  end

  test "a Mac a task already holds stays its own when its user cannot be made again", %{
    host: host,
    os_process: os_process
  } do
    creates = :counters.new(1, [])

    connect_host(host.id, self(), %{
      "create" => fn _params ->
        :counters.add(creates, 1, 1)
        if :counters.get(creates, 1) == 1, do: {:ok, %{"user" => "rail-task"}}, else: {:error, "the disk is full"}
      end
    })

    {:ok, _grant, _files} = Tools.grant_mac(os_process)
    assert {:error, "the disk is full"} = Tools.grant_mac(os_process)
    assert [%MacGrant{released_at: nil}] = Repo.all(MacGrant)
  end

  test "an error the Mac gives that is not a sentence is said as it came", %{host: host, os_process: os_process} do
    connect_host(host.id, self(), %{"create" => {:error, %{"code" => 28}}})
    assert {:error, ~s(%{"code" => 28})} = Tools.grant_mac(os_process)
  end

  test "a Mac that goes offline before it made the task's user lends nothing", %{host: host, os_process: os_process} do
    test_pid = self()

    spawn(fn ->
      {:ok, _owner} = Registry.register(HostRegistry, host.id, nil)
      send(test_pid, :host_up)
      receive(do: ({:call, _from, _ref, "create", _params} -> exit(:gone)))
    end)

    assert_receive :host_up

    assert {:error, "The Mac went offline before it could make the task's user."} = Tools.grant_mac(os_process)
  end

  test "a key ssh-keygen could not certify lends nothing, saying why", %{host: host, os_process: os_process} do
    connect_host(host.id, self(), %{"create" => {:ok, %{"user" => "rail-task"}}})
    _authority = Tools.ssh_authority_public_key()
    stub(Tools, :run, fn "ssh-keygen", _args, [stderr_to_stdout: true] -> {"ssh-keygen: out of entropy\n", 1} end)

    assert {:error, "ssh-keygen: out of entropy"} = Tools.grant_mac(os_process)
  end
end
