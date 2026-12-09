defmodule Rail.Tools.Actions.MarkBackendUsedUpTest do
  use Rail.DataCase, async: true

  alias Rail.Tools
  alias Rail.Tools.Schemas.Backend

  @limit %{type: "five_hour", resets_at: ~U[2099-01-01 00:00:00Z]}

  test "marks the window the turn hit used up on its account" do
    backend = Repo.insert!(%Backend{name: :claude, executable_path: "/usr/bin/true", status: :ready})

    assert {:ok, %Backend{}} = Tools.mark_backend_used_up(backend.id, @limit)
    assert %{used_up: [%{kind: :five_hour}]} = Backend.calculate_standing(Repo.reload!(backend), "claude-opus-5-5")
  end

  test "a turn on no account, or one since removed, marks nothing" do
    assert {:error, :backend_not_found} = Tools.mark_backend_used_up(nil, @limit)
    assert {:error, :backend_not_found} = Tools.mark_backend_used_up("bkd_gone", @limit)
  end
end
