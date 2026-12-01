defmodule Rail.Tools.Actions.CreateSandboxHostTest do
  use Rail.DataCase, async: true

  alias Rail.Tools
  alias Rail.Tools.HostSocket
  alias Rail.Tools.Schemas.SandboxHost

  test "adds a host with a control token Rail keeps only the hash of, and says so on the hosts topic" do
    Phoenix.PubSub.subscribe(Rail.PubSub, "sandbox_hosts")

    attrs = %{
      "name" => "dishbooks-mac-mini",
      "engine" => "mac",
      "platforms" => ["ios", "android"],
      "connection" => "access"
    }

    assert {:ok, %{host: %SandboxHost{id: id, engine: :mac, platforms: [:ios, :android]}, token: token}} =
             Tools.create_sandbox_host(system_scope(), attrs)

    assert {:ok, %HostSocket{host_id: ^id}} = HostSocket.connect([{"x-rail-host-token", token}], {:access, nil}, nil)
    assert_received {:sandbox_host_changed, ^id}
  end

  test "two hosts not removed may not share a name, and an invalid host is not added" do
    {_host, _token} = mac_host(%{"name" => "dishbooks-mac-mini"})

    assert {:error, changeset} =
             Tools.create_sandbox_host(system_scope(), %{
               "name" => "dishbooks-mac-mini",
               "engine" => "mac",
               "platforms" => ["ios"]
             })

    assert %{name: ["has already been taken"]} = errors_on(changeset)
  end

  test "only an admin adds hosts" do
    assert {:error, :not_authorized} = Tools.create_sandbox_host(temp_user_scope(), %{"name" => "dishbooks-mac-mini"})
  end
end
