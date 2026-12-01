defmodule Rail.Tools.Utils.AdmitSandboxesTest do
  # The cluster schedules pods, so a command waits for nothing of Rail's own: only an iOS or Android command waits, for
  # a Mac with that platform's simulator to be free.
  use Rail.DataCase, async: true

  alias Rail.Issues.Schemas.Issue
  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Run
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects
  alias Rail.Roles
  alias Rail.Tools
  alias Rail.Tools.Clients.Kube
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.OsProcess

  setup do
    tmp_dir = Path.join(System.tmp_dir!(), "admit_sandboxes_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(tmp_dir) end)
    key = "ADM#{System.unique_integer([:positive])}"

    {:ok, project} =
      Projects.create_project(system_scope(), %{
        name: "Admit",
        github_repo: "example/#{key}",
        github_installation_id: 1,
        key: key,
        default_branch: "main",
        clone_path: Path.join(tmp_dir, "clone"),
        sandbox_image: "registry.test/admit:1"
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
      for n <- 1..3 do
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
              branch_name: "admit-#{n}",
              checkout_path: Path.join(tmp_dir, "admit-#{n}"),
              scratch_path: Path.join(tmp_dir, "scratch-#{n}")
            },
            project.id
          )
          |> Repo.insert!()

        {:ok, run} =
          Pipeline.create_run(%{task_id: task.id, role_id: role.id, status: :running, started_at: DateTime.utc_now()})

        run
      end

    {mac, _token} = mac_host(%{"platforms" => ["ios"]})
    replies = %{"create" => fn %{sandbox: id} -> {:ok, %{"user" => "rail-#{String.downcase(id)}"}} end}

    %{mac: mac, project: project, replies: replies, runs: runs}
  end

  test "a command starts in its task's pod at once, whatever the others reserve", %{runs: runs} do
    for run <- runs do
      assert {:ok, %OsProcess{status: :running, sandbox_id: "sbx_" <> _id}} =
               Tools.start_command_process(run, :ci, "mix test", reserved_cpus: 64, reserved_memory_gb: 256)
    end
  end

  test "an iOS command borrows a free Mac, and starts with what its pod needs to reach it", %{
    mac: mac,
    replies: replies,
    runs: [%{task_id: task_id} = run | _rest]
  } do
    connect_host(mac.id, self(), replies)

    assert {:ok, %OsProcess{id: id, status: :running} = os_process} =
             Tools.start_command_process(run, :ci, "xcodebuild test", platform: :ios)

    assert_received {:host_call, "create", %{sandbox: ^task_id}}
    assert [%MacGrant{os_process_id: ^id, released_at: nil}] = Repo.all(from g in MacGrant, where: g.task_id == ^task_id)

    paths = for %{"path" => path} <- Jason.decode!(Repo.reload!(os_process).launch)["files"], do: path

    assert paths == [
             "/tmp/rail-mac/key",
             "/tmp/rail-mac/key-cert.pub",
             "/tmp/rail-mac/known_hosts",
             "/tmp/rail-mac/config"
           ]
  end

  test "an iOS command waits while the Mac is lent, saying so, and starts once it is given back", %{
    mac: mac,
    replies: replies,
    runs: [one, two | _rest]
  } do
    connect_host(mac.id, self(), replies)

    assert {:ok, %OsProcess{status: :running} = first} =
             Tools.start_command_process(one, :ci, "xcodebuild test", platform: :ios)

    assert {:ok, %OsProcess{status: :waiting_for_resources} = second} =
             Tools.start_command_process(two, :ci, "xcodebuild test", platform: :ios)

    assert %Run{status: :waiting_for_resources} = Repo.reload!(two)

    assert [
             "[rail] It waits for a Mac with the iOS Simulator, which another task is using. " <>
               "It starts on its own once one is free."
           ] = two |> Pipeline.list_run_events() |> Enum.map(& &1.line)

    Phoenix.PubSub.subscribe(Rail.PubSub, "run:#{two.id}")
    assert :ok = Tools.release_mac(first)

    assert %OsProcess{status: :running} = Repo.reload!(second)
    assert %Run{id: run_id, status: :running} = Repo.reload!(two)
    assert_receive {:run_changed, ^run_id}
  end

  test "an Android command waits for a Mac with the Android emulator", %{runs: [run | _rest]} do
    assert {:ok, %OsProcess{status: :waiting_for_resources}} =
             Tools.start_command_process(run, :ci, "gradle test", platform: :android)

    assert [
             "[rail] It waits for a Mac with the Android emulator, which another task is using. " <>
               "It starts on its own once one is free."
           ] = run |> Pipeline.list_run_events() |> Enum.map(& &1.line)
  end

  test "a Mac that can't make the task's user starts nothing, and says why", %{mac: mac, runs: [run | _rest]} do
    connect_host(mac.id, self(), %{"create" => {:error, "the disk is full"}})

    assert {:error, "Could not lend it a Mac: the disk is full"} =
             Tools.start_command_process(run, :ci, "xcodebuild test", platform: :ios)

    assert [%OsProcess{status: :failed, ended_reason: :failed_to_start}] = Tools.list_os_processes(run_id: run.id)
  end

  test "a command held for a Mac that then can't be lent one fails its run", %{
    mac: mac,
    runs: [%{task_id: first_task} = one, two | _rest]
  } do
    connect_host(mac.id, self(), %{
      "create" => fn
        %{sandbox: ^first_task} -> {:ok, %{"user" => "rail-first"}}
        %{sandbox: _second} -> {:error, "the disk is full"}
      end
    })

    assert {:ok, %OsProcess{status: :running} = first} =
             Tools.start_command_process(one, :ci, "xcodebuild test", platform: :ios)

    assert {:ok, %OsProcess{status: :waiting_for_resources} = second} =
             Tools.start_command_process(two, :ci, "xcodebuild test", platform: :ios)

    assert :ok = Tools.release_mac(first)

    assert %OsProcess{status: :finished, ended_reason: :failed_to_start} = Repo.reload!(second)
    # CI's own settling says it was stopped before it finished.
    assert %Run{status: :finished, exit_code: -1} = Repo.reload!(two)
  end

  @tag :real_spawn
  test "a command whose sandbox can't start once its turn comes fails its run", %{
    mac: mac,
    project: project,
    replies: replies,
    runs: [one, two | _rest]
  } do
    stub(Rail, :goth_enabled?, fn -> true end)
    stub(Goth, :fetch, fn Rail.Goth -> {:ok, %Goth.Token{token: "ya29.rail"}} end)
    stub(Rail.Git, :read_branch_file, fn _task, _path -> {:error, :missing} end)
    stub(Tools.FollowerSupervisor, :start_follower, fn _os_process -> {:ok, self()} end)
    Req.Test.expect(Kube, &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{})))

    Req.Test.expect(
      Kube,
      &(&1 |> Plug.Conn.put_status(201) |> Req.Test.json(%{"metadata" => %{"name" => "rail-pod"}}))
    )

    connect_host(mac.id, self(), replies)

    assert {:ok, %OsProcess{status: :running} = first} =
             Tools.start_command_process(one, :ci, "xcodebuild test", platform: :ios)

    assert {:ok, %OsProcess{status: :waiting_for_resources} = second} =
             Tools.start_command_process(two, :ci, "xcodebuild test", platform: :ios)

    Repo.update!(Ecto.Changeset.change(project, sandbox_image: nil))
    assert :ok = Tools.release_mac(first)

    assert %OsProcess{status: :finished, ended_reason: :failed_to_start} = Repo.reload!(second)

    assert %Run{status: :finished, exit_code: -1} = Repo.reload!(two)
  end
end
