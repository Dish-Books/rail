defmodule Rail.Support.BootTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Support.Boot
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Workers.RunSupportAgent

  test "start_link/1 stays out of the tree while adoption on boot is off" do
    assert Boot.start_link([]) == :ignore
  end

  test "start_link/1 queues the last node's passes again as soon as Rail boots", %{project: project} do
    %{id: id} = support_conversation(project)
    started = DateTime.shift(DateTime.utc_now(), minute: -10)

    Repo.update_all(from(c in Conversation, where: c.id == ^id),
      set: [drafting_since: started, agent_started_at: started]
    )

    stub(Rail, :adopt_on_boot?, fn -> true end)
    stub(Rail, :booted_at, fn -> DateTime.shift(DateTime.utc_now(), minute: -1) end)

    {:ok, pid} = Boot.start_link([])

    eventually(fn -> refute Process.alive?(pid) end)
    assert_enqueued(worker: RunSupportAgent, args: %{"conversation_id" => id})
    assert %Conversation{agent_started_at: nil} = Repo.get!(Conversation, id)
  end
end
