defmodule Rail.Repo.Migrations.IndexIssuesWorkflowId do
  @moduledoc false
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:issues, [:workflow_id, :inserted_at], concurrently: true)
  end
end
