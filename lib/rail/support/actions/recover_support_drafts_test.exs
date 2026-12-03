defmodule Rail.Support.Actions.RecoverSupportDraftsTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Support
  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Workers.RunSupportAgent

  setup %{project: project} do
    %{id: id} = support_conversation(project)
    started = DateTime.shift(DateTime.utc_now(), minute: -10)

    Repo.update_all(from(c in Conversation, where: c.id == ^id),
      set: [drafting_since: started, agent_started_at: started]
    )

    Phoenix.PubSub.subscribe(Rail.PubSub, "support")
    %{id: id, started: started}
  end

  test "queues a pass again when a deploy shut the last one down, and keeps the draft's start", %{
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
    assert %Conversation{drafting_since: ^started, agent_error: nil} = Repo.get!(Conversation, id)
  end

  test "queues a pass when the conversation is drafting with no job at all", %{id: id} do
    assert %{queued: 1, ended: 0} = Support.recover_support_drafts()
    assert_enqueued(worker: RunSupportAgent, args: %{"conversation_id" => id})
  end

  test "leaves a conversation whose pass is still running", %{id: id, started: started} do
    %{"conversation_id" => id}
    |> RunSupportAgent.new()
    |> Ecto.Changeset.change(state: "executing", inserted_at: started)
    |> Repo.insert!()

    assert %{queued: 0, ended: 0} = Support.recover_support_drafts()
    refute_enqueued(worker: RunSupportAgent, args: %{"conversation_id" => id})
  end

  test "leaves a job that stopped in the last minute for the request that may be queueing it", %{id: id} do
    %{"conversation_id" => id} |> RunSupportAgent.new() |> Ecto.Changeset.change(state: "discarded") |> Repo.insert!()

    assert %{queued: 0, ended: 0} = Support.recover_support_drafts()
    assert %Conversation{agent_error: nil} = Repo.get!(Conversation, id)
  end

  test "ends drafting with an error when the last pass gave up any other way", %{id: id, started: started} do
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
