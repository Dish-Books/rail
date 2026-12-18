defmodule Rail.Repo.Migrations.IndexPlanCommentsDocumentVersionId do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:plan_comments, [:document_version_id], concurrently: true)
  end
end
