defmodule Rail.Tools.Schemas.SandboxHostTest do
  use Rail.DataCase, async: true

  alias Rail.Tools.Schemas.SandboxHost

  test "a new Mac needs a name, a way in and a platform" do
    changeset = SandboxHost.create_changeset(%SandboxHost{connection: nil}, %{"name" => " ", "platforms" => [""]})

    assert %{name: ["can't be blank"], platforms: ["pick at least one"], connection: ["can't be blank"]} =
             errors_on(changeset)
  end

  test "names and client IDs are trimmed, and the blank a form sends beside its boxes is dropped" do
    changeset =
      SandboxHost.create_changeset(%SandboxHost{}, %{
        "name" => "  dishbooks-mac-mini  ",
        "platforms" => ["", "ios", "android"],
        "access_client_id" => " abc.access "
      })

    assert changeset.valid?

    assert %{name: "dishbooks-mac-mini", platforms: [:ios, :android], access_client_id: "abc.access", connection: :access} =
             Ecto.Changeset.apply_changes(changeset)
  end

  test "a Mac lends iOS and Android, over Access or a private network" do
    assert SandboxHost.platforms() == [:ios, :android]
    assert SandboxHost.connections() == [:access, :private]

    assert %{platforms: ["pick at least one", "is invalid"]} =
             errors_on(SandboxHost.create_changeset(%SandboxHost{}, %{"name" => "mac", "platforms" => ["web"]}))
  end

  test "what a Mac said of itself is recorded as it connects" do
    now = DateTime.utc_now()

    assert %{reported: %{"slots" => 1}, connected_at: ^now, address: "10.0.0.5"} =
             %SandboxHost{}
             |> SandboxHost.connection_changeset(%{reported: %{"slots" => 1}, connected_at: now, address: "10.0.0.5"})
             |> Ecto.Changeset.apply_changes()
  end
end
