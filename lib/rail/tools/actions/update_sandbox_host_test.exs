defmodule Rail.Tools.Actions.UpdateSandboxHostTest do
  use Rail.DataCase, async: true

  alias Rail.Tools
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.SandboxHost

  test "changes a host's platforms and keeps its connection while its way in is the same" do
    {host, _token} = mac_host()
    connect_host(host.id, self())

    assert {:ok, %SandboxHost{platforms: [:ios]}} =
             Tools.update_sandbox_host(system_scope(), host, %{"platforms" => ["", "ios"]})

    assert is_pid(HostSocket.whereis(host.id))
    refute_received {:host_got, :disconnect}
  end

  test "a host whose way in changed is dropped, to connect again that way" do
    {host, _token} = mac_host()
    connect_host(host.id, self())

    assert {:ok, %SandboxHost{connection: :private}} =
             Tools.update_sandbox_host(system_scope(), host, %{"connection" => "private"})

    assert_receive {:host_got, :disconnect}
  end

  test "an invalid change is refused, and only an admin changes hosts" do
    {host, _token} = mac_host()
    assert {:error, changeset} = Tools.update_sandbox_host(system_scope(), host, %{"name" => ""})
    assert %{name: ["can't be blank"]} = errors_on(changeset)
    assert {:error, :not_authorized} = Tools.update_sandbox_host(temp_user_scope(), host, %{"name" => "x"})
  end
end
