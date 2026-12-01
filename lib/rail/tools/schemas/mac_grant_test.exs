defmodule Rail.Tools.Schemas.MacGrantTest do
  use Rail.DataCase, async: true

  alias Rail.Tools.Schemas.MacGrant

  test "a grant names what it is for, its certificate's serial and when it ends, and casts none of what it is for" do
    changeset = MacGrant.changeset(%MacGrant{}, %{task_id: "tsk_1", host_id: "hst_1", sandbox_id: "tsk_1"})

    assert %{task_id: ["can't be blank"], host_id: ["can't be blank"], sandbox_id: ["can't be blank"]} =
             errors_on(changeset)

    assert %{serial: ["can't be blank"], expires_at: ["can't be blank"]} = errors_on(changeset)

    attrs = %{mac_user: "rail-1", serial: 7, expires_at: DateTime.utc_now()}

    assert %Ecto.Changeset{valid?: true} =
             MacGrant.changeset(%MacGrant{task_id: "tsk_1", host_id: "hst_1", sandbox_id: "tsk_1"}, attrs)
  end

  test "lets its task in until it is released or its certificate runs out" do
    now = DateTime.utc_now()
    later = DateTime.shift(now, hour: 1)

    assert MacGrant.live?(%MacGrant{expires_at: later})
    refute MacGrant.live?(%MacGrant{expires_at: later, released_at: now})
    refute MacGrant.live?(%MacGrant{expires_at: now}, DateTime.shift(now, second: 1))
    refute MacGrant.live?(%MacGrant{expires_at: DateTime.shift(now, second: -1)})
  end
end
