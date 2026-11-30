defmodule Rail.Mcp.Actions.RegisterPassTest do
  use Rail.DataCase, async: true

  alias Rail.Mcp
  alias Rail.Mcp.RunContext
  alias Rail.Roles
  alias Rail.Roles.Schemas.Role

  setup %{project: project} do
    {:ok, role} = Roles.get_role(project_id: project.id, stage: :curator)
    dir = Path.join(System.tmp_dir!(), "register_pass_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{result_path: Path.join(dir, "result.json"), role: role}
  end

  test "a pass's token is good while the process that runs it lives, and hands its result in", %{
    result_path: result_path,
    role: %Role{id: role_id} = role
  } do
    {token, _hash} = Mcp.issue_run_token()
    assert {:error, :invalid_token} = Mcp.authenticate_run_token(token)

    assert :ok = Mcp.register_pass(token, role, result_path)

    assert {:ok, %RunContext{os_process: nil, user: nil, role: %Role{id: ^role_id}, result_path: ^result_path} = context} =
             Mcp.authenticate_run_token(token)

    assert {:ok, tools} = Mcp.list_run_tools(context)
    assert Enum.any?(tools, &(&1["name"] == "submit_result"))

    assert {:error, {:refused, "submit_result takes `result`" <> _rest}} =
             Mcp.call_run_tool(context, "submit_result", %{"result" => "not an object"})

    assert {:error, {:refused, _text}} = Mcp.call_run_tool(context, "submit_result", nil)
    refute File.exists?(result_path)

    assert {:ok, %{"content" => [%{"text" => "Saved." <> _rest}]}} =
             Mcp.call_run_tool(context, "submit_result", %{"result" => %{"observations" => []}})

    assert Jason.decode!(File.read!(result_path)) == %{"observations" => []}
  end

  test "a turn's tools have no submit_result, and a pass whose role is gone, or whose process ended, is refused", %{
    result_path: result_path,
    role: role
  } do
    assert {:ok, tools} = Mcp.list_run_tools(%RunContext{role: role})
    refute Enum.any?(tools, &(&1["name"] == "submit_result"))
    assert {:error, :unknown_tool} = Mcp.call_run_tool(%RunContext{role: role}, "submit_result", %{"result" => %{}})

    {gone, _hash} = Mcp.issue_run_token()
    :ok = Mcp.register_pass(gone, %{role | id: "rol_01m8missingmissingmissing0"}, result_path)
    assert {:error, :invalid_token} = Mcp.authenticate_run_token(gone)

    {ended, _hash} = Mcp.issue_run_token()
    test_pid = self()

    pid =
      spawn(fn ->
        :ok = Mcp.register_pass(ended, role, result_path)
        send(test_pid, :registered)
      end)

    assert_receive :registered
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    eventually(fn -> assert {:error, :invalid_token} = Mcp.authenticate_run_token(ended) end)
  end
end
