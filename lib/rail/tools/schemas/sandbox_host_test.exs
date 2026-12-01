defmodule Rail.Tools.Schemas.SandboxHostTest do
  use Rail.DataCase, async: true

  alias Rail.Tools.Schemas.SandboxHost

  test "a new host needs an engine, a name, a way in and a platform" do
    changeset = SandboxHost.create_changeset(%SandboxHost{connection: nil}, %{"name" => " ", "platforms" => [""]})

    assert %{
             engine: ["can't be blank"],
             name: ["can't be blank"],
             platforms: ["pick at least one"],
             connection: ["can't be blank"]
           } = errors_on(changeset)
  end

  test "names and client IDs are trimmed, and the blank a form sends beside its boxes is dropped" do
    changeset =
      SandboxHost.create_changeset(%SandboxHost{}, %{
        "engine" => "mac",
        "name" => "  dishbooks-mac-mini  ",
        "platforms" => ["", "ios", "android"],
        "access_client_id" => " abc.access "
      })

    assert changeset.valid?

    assert %{name: "dishbooks-mac-mini", platforms: [:ios, :android], access_client_id: "abc.access", connection: :access} =
             Ecto.Changeset.apply_changes(changeset)
  end

  test "an engine stays as it was made" do
    host = %SandboxHost{engine: :mac, name: "dishbooks-mac-mini", platforms: [:ios], connection: :access}
    refute Map.has_key?(SandboxHost.changeset(host, %{"engine" => "k8s"}).changes, :engine)
  end

  test "only a Mac that is not removed takes sandboxes" do
    assert SandboxHost.placeable?(%SandboxHost{engine: :mac})
    refute SandboxHost.placeable?(%SandboxHost{engine: :mac, removed_at: DateTime.utc_now()})
    refute SandboxHost.placeable?(%SandboxHost{engine: :k8s})
    assert SandboxHost.engines() == [:mac, :k8s]
    assert SandboxHost.platforms() == [:web, :ios, :android]
    assert SandboxHost.connections() == [:access, :private]
  end
end
