defmodule Rail.Repo.Migrations.AddDocumentToViewedFiles do
  @moduledoc false
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    alter table(:viewed_files) do
      add :document, :text, null: false, default: "diff"
    end

    create unique_index(:viewed_files, [:task_id, :user_id, :document, :path], concurrently: true)
    drop index(:viewed_files, [:task_id, :user_id, :path], concurrently: true)

    execute("SELECT 1", "DELETE FROM viewed_files WHERE document <> 'diff'")
  end
end
