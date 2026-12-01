defmodule Rail.Mcp.Utils.RunToolDeviceConnectTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolDeviceConnect

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools
  alias Rail.Tools.Schemas.MacGrant
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    task = %Task{
      id: "tsk_device",
      project_id: project.id,
      scratch_path: "/srv/rail/scratch",
      project: %Project{account_seed_command: "bin/seed"}
    }

    ios = %OsProcess{id: "proc_ios", platform: :ios, task_id: task.id}
    stub(Pipeline, :ensure_platform_setup, fn ^task, ^ios -> :ok end)

    # The device is on the Mac the task borrows first, whose key goes in the pod and whose shell gets the platform's
    # environment over SSH.
    key = [%{path: "/tmp/rail-mac/config", data: "Host mac\n", mode: 0o600}]
    stub(Tools, :grant_mac, fn ^ios, [platform: :ios] -> {:ok, %MacGrant{}, key} end)
    stub(Tools, :put_sandbox_files, fn _task, ^key -> :ok end)

    stub(Tools, :run_in_sandbox, fn ^ios, "ssh -F /tmp/rail-mac/config mac 'cat > ~/.rail-env'" <> _env ->
      {:ok, %{exit_code: 0, output: ""}}
    end)

    %{task: task, ios: ios}
  end

  test "boots the device, installs the app, and signs it in with the seed's link", %{task: task, ios: ios} do
    stub(Tools, :run_in_sandbox, fn
      ^ios, "ssh -F /tmp/rail-mac/config mac" <> _env ->
        {:ok, %{exit_code: 0, output: ""}}

      ^ios, "bin/seed" ->
        {:ok, %{exit_code: 0, output: "made ana@example.com\nhttp://localhost:4123/auth/magic?token=abc.\n"}}
    end)

    expect(Tools, :run_device, fn ^ios, "connect", opts ->
      assert opts == [app: "/srv/rail/w/build/App.app", link: "http://localhost:4123/auth/magic?token=abc", port: 4123]
      {:ok, "app: com.dishbooks.app\ndevice: ABC-123\n"}
    end)

    assert {:ok, said} = run_tool_device_connect(task, %{"app" => "/srv/rail/w/build/App.app"}, os_process: ios)
    assert said =~ "device: ABC-123"
    assert said =~ "Signed in as: ana@example.com"
    assert said =~ "maestro test"
  end

  # The setup's stub runs only the Mac's environment, so a seed run would fail the test.
  test "with no app the device boots with nobody signed in", %{task: task, ios: ios} do
    expect(Tools, :run_device, fn ^ios, "connect", [app: nil, link: nil, port: nil] -> {:ok, "device: ABC\n"} end)

    assert {:ok, said} = run_tool_device_connect(task, %{}, os_process: ios)
    refute said =~ "Signed in"
  end

  test "a project with no seed says so", %{task: task, ios: ios} do
    task = %{task | project: %Project{account_seed_command: nil}}
    stub(Pipeline, :ensure_platform_setup, fn _task, ^ios -> :ok end)
    expect(Tools, :run_device, fn ^ios, "connect", [app: "/a.app", link: nil, port: nil] -> {:ok, "device: ABC\n"} end)

    assert {:ok, said} = run_tool_device_connect(task, %{"app" => "/a.app"}, os_process: ios)
    assert said =~ "Account seed: none"
  end

  test "a seed that prints no link is said, and nothing boots", %{task: task, ios: ios} do
    stub(Tools, :run_in_sandbox, fn
      ^ios, "ssh -F /tmp/rail-mac/config mac" <> _env -> {:ok, %{exit_code: 0, output: ""}}
      ^ios, "bin/seed" -> {:ok, %{exit_code: 0, output: "nothing"}}
    end)

    reject(Tools, :run_device, 3)

    assert {:refused, said} = run_tool_device_connect(task, %{"app" => "/a.app"}, os_process: ios)
    assert said =~ "printed no link"
  end

  test "a device that would not ready is said with what its script printed", %{task: task, ios: ios} do
    task = %{task | project: %Project{}}
    stub(Pipeline, :ensure_platform_setup, fn _task, ^ios -> :ok end)
    expect(Tools, :run_device, fn ^ios, "connect", _opts -> {:error, {:failed, "The simulator did not boot."}} end)

    assert {:refused, said} = run_tool_device_connect(task, %{}, os_process: ios)
    assert said =~ "The simulator did not boot."
  end

  test "a Mac that cannot be lent readies nothing", %{task: task, ios: ios} do
    expect(Tools, :grant_mac, fn ^ios, [platform: :ios] -> {:error, :busy} end)
    reject(Pipeline, :ensure_platform_setup, 2)
    reject(Tools, :run_device, 3)

    assert {:refused, "Every Mac with that simulator is lent to another task. Try again later."} =
             run_tool_device_connect(task, %{}, os_process: ios, wait_ms: 0)
  end

  test "web's agents, a relative app and a setup that fails are refused", %{task: task, ios: ios} do
    reject(Tools, :run_device, 3)

    assert {:refused, said} = run_tool_device_connect(task, %{}, os_process: %OsProcess{platform: :web})
    assert said =~ "use browser_connect"

    assert {:refused, said} = run_tool_device_connect(task, %{"app" => "build/App.app"}, os_process: ios)
    assert said =~ "absolute path"

    expect(Pipeline, :ensure_platform_setup, fn ^task, ^ios -> {:refused, "iOS's setup script exited with 1"} end)
    assert {:refused, "iOS's setup script exited with 1"} = run_tool_device_connect(task, %{}, os_process: ios)
  end
end
