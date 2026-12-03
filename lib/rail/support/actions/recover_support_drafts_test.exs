defmodule Rail.Support.Actions.RecoverSupportDraftsTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Support
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Workers.RunSupportAgent

  setup %{project: project} do
    %{id: id} = support_conversation(project)
    started = DateTime.shift(DateTime.utc_now(), minute: -10)
    stub(Rail, :booted_at, fn -> DateTime.shift(DateTime.utc_now(), hour: -1) end)
    Repo.update_all(from(c in Conversation, where: c.id == ^id), set: [drafting_since: started])
    Phoenix.PubSub.subscribe(Rail.PubSub, "support")
    %{id: id, started: started}
  end

  describe "after a deploy" do
    setup %{id: id, started: started} do
      stub(Rail, :booted_at, fn -> DateTime.shift(DateTime.utc_now(), minute: -1) end)

      Repo.update_all(from(c in Conversation, where: c.id == ^id),
        set: [agent_started_at: started, mcp_token_hash: "old"]
      )

      :ok
    end

    test "a pass the last node claimed and shut down is released and queued at once, keeping the draft's start", %{
      id: id,
      started: started
    } do
      %{"conversation_id" => id}
      |> RunSupportAgent.new()
      |> Ecto.Changeset.change(
        state: "cancelled",
        inserted_at: started,
        errors: [
          %{
            "attempt" => 1,
            "at" => "2026-12-03T18:01:30Z",
            "error" => "** (Oban.PerformError) Rail.Support.Workers.RunSupportAgent failed with {:cancel, :shutdown}"
          }
        ]
      )
      |> Repo.insert!()

      assert %{queued: 1, ended: 0} = Support.recover_support_drafts()
      assert_enqueued(worker: RunSupportAgent, args: %{"conversation_id" => id})

      assert %Conversation{drafting_since: ^started, agent_started_at: nil, mcp_token_hash: nil, agent_error: nil} =
               Repo.get!(Conversation, id)
    end

    test "a pass the last node left executing is released and queued at once", %{id: id, started: started} do
      %{"conversation_id" => id}
      |> RunSupportAgent.new()
      |> Ecto.Changeset.change(state: "executing", inserted_at: started, attempted_at: started)
      |> Repo.insert!()

      assert %{queued: 1, ended: 0} = Support.recover_support_drafts()
      assert_enqueued(worker: RunSupportAgent, args: %{"conversation_id" => id})
      assert %Conversation{agent_started_at: nil} = Repo.get!(Conversation, id)
    end

    test "a job the last node was running before it claimed the conversation is queued again", %{
      id: id,
      started: started
    } do
      Repo.update_all(from(c in Conversation, where: c.id == ^id), set: [agent_started_at: nil])

      %{"conversation_id" => id}
      |> RunSupportAgent.new()
      |> Ecto.Changeset.change(state: "executing", inserted_at: started, attempted_at: started)
      |> Repo.insert!()

      assert %{queued: 1, ended: 0} = Support.recover_support_drafts()
      assert_enqueued(worker: RunSupportAgent, args: %{"conversation_id" => id})
    end
  end

  test "queues a pass again when this node shut one down before it claimed the conversation", %{
    id: id,
    started: started
  } do
    %{"conversation_id" => id}
    |> RunSupportAgent.new()
    |> Ecto.Changeset.change(
      state: "cancelled",
      inserted_at: started,
      errors: [
        %{
          "attempt" => 1,
          "at" => "2026-12-03T18:01:30Z",
          "error" => "** (Oban.PerformError) Rail.Support.Workers.RunSupportAgent failed with {:cancel, :shutdown}"
        }
      ]
    )
    |> Repo.insert!()

    assert %{queued: 1, ended: 0} = Support.recover_support_drafts()
    assert_enqueued(worker: RunSupportAgent, args: %{"conversation_id" => id})
  end

  test "ends drafting when someone cancelled the pass by hand", %{id: id, started: started} do
    %{"conversation_id" => id}
    |> RunSupportAgent.new()
    |> Ecto.Changeset.change(state: "cancelled", inserted_at: started)
    |> Repo.insert!()

    assert %{queued: 0, ended: 1} = Support.recover_support_drafts()
    assert %Conversation{drafting_since: nil} = Repo.get!(Conversation, id)
  end

  test "leaves a pass that is waiting its turn", %{id: id, started: started} do
    %{"conversation_id" => id}
    |> RunSupportAgent.new(schedule_in: 30)
    |> Ecto.Changeset.change(inserted_at: started)
    |> Repo.insert!()

    assert %{queued: 0, ended: 0} = Support.recover_support_drafts()
  end

  test "queues a pass when the conversation is drafting with no job at all", %{id: id} do
    assert %{queued: 1, ended: 0} = Support.recover_support_drafts()
    assert_enqueued(worker: RunSupportAgent, args: %{"conversation_id" => id})
  end

  test "leaves a pass this node is running", %{id: id, started: started} do
    Repo.update_all(from(c in Conversation, where: c.id == ^id), set: [agent_started_at: started])

    %{"conversation_id" => id}
    |> RunSupportAgent.new()
    |> Ecto.Changeset.change(state: "executing", inserted_at: started, attempted_at: started)
    |> Repo.insert!()

    assert %{queued: 0, ended: 0} = Support.recover_support_drafts()
    refute_enqueued(worker: RunSupportAgent, args: %{"conversation_id" => id})
    assert %Conversation{agent_started_at: ^started} = Repo.get!(Conversation, id)
  end

  test "leaves a job that stopped in the last minute for the request that may be queueing it", %{id: id} do
    %{"conversation_id" => id} |> RunSupportAgent.new() |> Ecto.Changeset.change(state: "discarded") |> Repo.insert!()

    assert %{queued: 0, ended: 0} = Support.recover_support_drafts()
    assert %Conversation{agent_error: nil} = Repo.get!(Conversation, id)
  end

  test "ends drafting with an error when the last pass gave up any other way", %{id: id, started: started} do
    Repo.update_all(from(c in Conversation, where: c.id == ^id), set: [agent_started_at: started])

    %{"conversation_id" => id}
    |> RunSupportAgent.new()
    |> Ecto.Changeset.change(
      state: "discarded",
      inserted_at: started,
      errors: [%{"attempt" => 3, "at" => "2026-12-03T18:01:30Z", "error" => "killed"}]
    )
    |> Repo.insert!()

    assert %{queued: 0, ended: 1} = Support.recover_support_drafts()
    refute_enqueued(worker: RunSupportAgent, args: %{"conversation_id" => id})
    assert_receive {:support_changed, ^id}

    assert %Conversation{drafting_since: nil, agent_started_at: nil, agent_error: "The agent's pass stopped" <> _rest} =
             Repo.get!(Conversation, id)
  end
end
