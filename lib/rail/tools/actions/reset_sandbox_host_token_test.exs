defmodule Rail.Tools.Actions.ResetSandboxHostTokenTest do
  use Rail.DataCase, async: true

  alias Rail.Tools
  alias Rail.Tools.HostSocket

  test "a new token replaces the old one, and the old one's connection drops" do
    {host, old} = mac_host()
    connect_host(host.id, self())

    assert {:ok, %{host: %{id: id}, token: new}} = Tools.reset_sandbox_host_token(system_scope(), host)
    assert new != old
    assert_receive {:host_got, :disconnect}
    assert :error = HostSocket.connect([{"x-rail-host-token", old}], {:access, nil}, nil)
    assert {:ok, %HostSocket{host_id: ^id}} = HostSocket.connect([{"x-rail-host-token", new}], {:access, nil}, nil)
  end

  test "only an admin makes a new token" do
    {host, _token} = mac_host()
    assert {:error, :not_authorized} = Tools.reset_sandbox_host_token(temp_user_scope(), host)
  end
end
