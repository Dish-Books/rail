defmodule Rail.Repo.Migrations.AddSupportConversationToIssues do
  use Ecto.Migration

  def change do
    alter table(:issues) do
      add :support_conversation_id, references(:support_conversations)
    end
  end
end
