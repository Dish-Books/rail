defmodule Rail.Tools.Actions.RemoveSandboxHostTest do
  use Rail.DataCase, async: true

  alias Rail.Tools
  alias Rail.Tools.Schemas.SandboxHost

  test "takes a host off the list, drops it, and its token opens nothing after" do
    {host, token} = mac_host(%{"name" => "dishbooks-mac-mini"})
    connect_host(host.id, self())

    assert {:ok, %SandboxHost{removed_at: %DateTime{}, token_hash: nil}} = Tools.remove_sandbox_host(system_scope(), host)
    assert_receive {:host_got, :disconnect}
    assert :error = Tools.HostSocket.connect([{"x-rail-host-token", token}], {:access, nil}, "203.0.113.7")
    refute Enum.any?(Tools.list_sandbox_hosts(), &(&1.host && &1.host.id == host.id))

    # Its name is free again.
    assert {_again, _token} = mac_host(%{"name" => "dishbooks-mac-mini"})
  end

  test "only an admin removes hosts" do
    {host, _token} = mac_host()
    assert {:error, :not_authorized} = Tools.remove_sandbox_host(temp_user_scope(), host)
  end
end
