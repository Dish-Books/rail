defmodule Rail.Repo.Migrations.CreateDocumentVersions do
  use Ecto.Migration

  def change do
    create table(:document_versions) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :target, :text, null: false
      add :custom_stage, :text
      add :round, :integer
      add :text, :text
      add :fields, :map

      timestamps(updated_at: false)
    end

    create index(:document_versions, [:task_id, :target, :inserted_at])

    alter table(:plan_comments) do
      add :document_version_id, references(:document_versions)
    end
  end
end
