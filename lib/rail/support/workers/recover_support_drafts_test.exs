defmodule Rail.Support.Workers.RecoverSupportDraftsTest do
  use Rail.DataCase, async: true
  use Oban.Testing, repo: Rail.Repo

  alias Rail.Support.Schemas.Conversation
  alias Rail.Support.Workers.RecoverSupportDrafts

  test "queues a pass for a drafting conversation that has no job", %{project: project} do
    %{id: id} = support_conversation(project)
    Repo.update_all(from(c in Conversation, where: c.id == ^id), set: [drafting_since: DateTime.utc_now()])

    assert :ok = perform_job(RecoverSupportDrafts, %{})
    assert_enqueued(worker: Rail.Support.Workers.RunSupportAgent, args: %{"conversation_id" => id})
  end
end
