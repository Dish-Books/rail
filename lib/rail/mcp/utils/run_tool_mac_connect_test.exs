defmodule Rail.Mcp.Utils.RunToolMacConnectTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolMacConnect

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.PlatformSettings
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.OsProcess

  setup do
    project =
      Repo.insert!(%Project{
        name: "Mac Project",
        github_repo: "example/mac-#{System.unique_integer([:positive])}",
        github_installation_id: 1,
        key: "MAC",
        default_branch: "main",
        clone_path: "/tmp/repos/mac",
        platform_settings: [
          %PlatformSettings{platform: :ios, env: %{"DEVELOPER_DIR" => "/Applications/Xcode 17.app/Contents/Developer"}},
          %PlatformSettings{platform: :android, env: %{"GREETING" => "it's"}}
        ]
      })

    task = %Task{id: "tsk_mac", project_id: project.id, checkout_path: "/srv/rail/checkouts/mac-1"}
    engineer = %OsProcess{id: "proc_engineer", platform: :web, task_id: task.id}
    files = [%{path: "/tmp/rail-mac/config", data: "Host mac\n", mode: 0o600}]

    %{task: task, engineer: engineer, files: files}
  end

  test "lends a Mac for the platform asked, puts its key in the pod, writes the platform's environment and says how",
       %{task: task, engineer: engineer, files: files} do
    expect(Tools, :grant_mac, fn ^engineer, [platform: :ios] -> {:ok, %MacGrant{}, files} end)
    expect(Tools, :put_sandbox_files, fn ^task, ^files -> :ok end)

    expect(Tools, :run_in_sandbox, fn ^engineer, command ->
      assert command ==
               "ssh -F /tmp/rail-mac/config mac 'cat > ~/.rail-env' <<'RAIL_ENV'\n" <>
                 "export DEVELOPER_DIR='/Applications/Xcode 17.app/Contents/Developer'\nRAIL_ENV\n"

      {:ok, %{exit_code: 0, output: ""}}
    end)

    assert {:ok, said} = run_tool_mac_connect(task, %{"platform" => "ios"}, os_process: engineer)
    assert said =~ "The Mac is yours until your turn ends or you call mac_release."
    assert said =~ "`ssh -F /tmp/rail-mac/config mac '<command>'`"

    assert said =~
             "`rsync -a --delete --filter=':- .gitignore' -e 'ssh -F /tmp/rail-mac/config mac' ./ " <>
               "mac:/srv/rail/checkouts/mac-1/` copies your checkout there first, leaving what git ignores"
  end

  # QA and the demo on Android work on the platform they check, so they need not say it.
  test "lends a Mac for the agent's own platform when it names none, quoting its environment for the shell", %{
    task: task,
    files: files
  } do
    android = %OsProcess{id: "proc_qa", platform: :android, task_id: task.id}
    expect(Tools, :grant_mac, fn ^android, [platform: :android] -> {:ok, %MacGrant{}, files} end)
    stub(Tools, :put_sandbox_files, fn _task, _files -> :ok end)

    expect(Tools, :run_in_sandbox, fn ^android, command ->
      assert command =~ ~S(export GREETING='it'\''s')
      {:ok, %{exit_code: 0, output: ""}}
    end)

    assert {:ok, _said} = run_tool_mac_connect(task, %{}, os_process: android)
  end

  test "a web agent that names no platform is asked for one, and nothing is lent", %{task: task, engineer: engineer} do
    reject(Tools, :grant_mac, 2)

    for arguments <- [%{}, %{"platform" => "windows"}] do
      assert {:refused, "Say which `platform` you need the Mac for: `ios` or `android`."} =
               run_tool_mac_connect(task, arguments, os_process: engineer)
    end
  end

  # A Mac serves one task at a time, so one another task holds is asked for again until it is free.
  test "waits while every Mac is lent to another task", %{task: task, engineer: engineer, files: files} do
    expect(Tools, :grant_mac, fn ^engineer, [platform: :android] -> {:error, :busy} end)
    expect(Tools, :grant_mac, fn ^engineer, [platform: :android] -> {:ok, %MacGrant{}, files} end)
    expect(Tools, :put_sandbox_files, fn ^task, ^files -> :ok end)
    expect(Tools, :run_in_sandbox, fn ^engineer, _command -> {:ok, %{exit_code: 0, output: ""}} end)

    assert {:ok, _said} =
             run_tool_mac_connect(task, %{"platform" => "android"}, os_process: engineer, wait_ms: 60_000, poll_ms: 0)
  end

  test "is refused once its wait for a Mac is over, and nothing is put in the pod", %{task: task, engineer: engineer} do
    expect(Tools, :grant_mac, fn ^engineer, [platform: :ios] -> {:error, :busy} end)
    reject(Tools, :put_sandbox_files, 2)

    assert {:refused, "Every Mac with that simulator is lent to another task. Try again later."} =
             run_tool_mac_connect(task, %{"platform" => "ios"}, os_process: engineer, wait_ms: 0)
  end

  test "a Mac that could not be lent is said with why", %{task: task, engineer: engineer} do
    expect(Tools, :grant_mac, fn ^engineer, _opts -> {:error, "no Mac offers Android"} end)
    reject(Tools, :put_sandbox_files, 2)

    assert {:refused, "No Mac could be lent: no Mac offers Android"} =
             run_tool_mac_connect(task, %{"platform" => "android"}, os_process: engineer)
  end

  test "a Mac lent but not reached over SSH is said with what ssh printed", %{
    task: task,
    engineer: engineer,
    files: files
  } do
    stub(Tools, :grant_mac, fn ^engineer, _opts -> {:ok, %MacGrant{}, files} end)
    stub(Tools, :put_sandbox_files, fn _task, _files -> :ok end)

    expect(Tools, :run_in_sandbox, fn ^engineer, _command ->
      {:ok, %{exit_code: 255, output: "ssh: connect to host mac: Connection refused\n"}}
    end)

    assert {:refused, "The Mac was lent, but could not be reached over SSH: ssh: connect to host mac: Connection refused"} =
             run_tool_mac_connect(task, %{"platform" => "ios"}, os_process: engineer)

    expect(Tools, :run_in_sandbox, fn ^engineer, _command -> {:error, :not_running} end)

    assert {:refused, "The Mac was lent, but could not be reached over SSH: :not_running"} =
             run_tool_mac_connect(task, %{"platform" => "ios"}, os_process: engineer)
  end

  test "a key that could not be put in the pod is the error the pod gave", %{
    task: task,
    engineer: engineer,
    files: files
  } do
    expect(Tools, :grant_mac, fn ^engineer, _opts -> {:ok, %MacGrant{}, files} end)
    expect(Tools, :put_sandbox_files, fn ^task, ^files -> {:error, :not_running} end)
    reject(Tools, :run_in_sandbox, 2)

    assert {:error, :not_running} = run_tool_mac_connect(task, %{"platform" => "ios"}, os_process: engineer)
  end
end
