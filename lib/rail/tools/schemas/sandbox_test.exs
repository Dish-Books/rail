defmodule Rail.Tools.Schemas.SandboxTest do
  use Rail.DataCase, async: true

  alias Rail.Tools.Schemas.Sandbox

  test "a task's sandbox needs its task, its image and its claim" do
    assert %{task_id: ["can't be blank"], image: ["can't be blank"], volume: ["can't be blank"], status: _blank} =
             errors_on(Sandbox.changeset(%Sandbox{}, %{}))

    assert Sandbox.changeset(%Sandbox{task_id: "tsk_1"}, %{image: "app:1", volume: "rail-sbx", status: :stopped}).valid?
  end

  test "a pass's sandbox needs its project and account, and no claim" do
    changeset = Sandbox.pass_changeset(%Sandbox{}, %{image: "app:1", status: :starting, mcp_token_hash: "hash"})

    assert %{project_id: ["can't be blank"], backend_id: ["can't be blank"]} = errors = errors_on(changeset)
    refute Map.has_key?(errors, :volume)
    refute Map.has_key?(errors, :task_id)
    assert %{kind: :pass, mcp_token_hash: "hash"} = Ecto.Changeset.apply_changes(changeset)
  end

  test "a task's sandbox can't take a pass's MCP token" do
    changeset =
      Sandbox.changeset(%Sandbox{task_id: "tsk_1"}, %{image: "app:1", volume: "v", status: :stopped, mcp_token_hash: "h"})

    refute Map.has_key?(changeset.changes, :mcp_token_hash)
  end

  test "what its pod last said is kept for a person" do
    assert %{note: "0/4 nodes are available"} =
             %Sandbox{task_id: "tsk_1", image: "app:1", volume: "v", status: :starting}
             |> Sandbox.changeset(%{note: "0/4 nodes are available"})
             |> Ecto.Changeset.apply_changes()
  end

  test "a sandbox is live while it has a pod" do
    assert Sandbox.live?(%Sandbox{status: :starting})
    assert Sandbox.live?(%Sandbox{status: :running})
    refute Sandbox.live?(%Sandbox{status: :stopped})
    refute Sandbox.live?(%Sandbox{status: :ended})
  end
end
