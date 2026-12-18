defmodule Rail.Repo.Migrations.IndexSupportIssueLinks do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:issues, [:support_conversation_id], concurrently: true)
    create index(:support_items, [:existing_issue_id], concurrently: true)
    create index(:triage_items, [:existing_issue_id], concurrently: true)
    create index(:triage_threads, [:support_conversation_id], concurrently: true)
  end
end
