defmodule Rail.Repo.Migrations.IndexTriageItemsCreatedIssueId do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:triage_items, [:created_issue_id], concurrently: true)
  end
end
