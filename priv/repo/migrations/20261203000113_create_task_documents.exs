defmodule Rail.Repo.Migrations.CreateTaskDocuments do
  @moduledoc false
  use Ecto.Migration

  def change do
    create table(:task_reports) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :role, :text, null: false
      add :body, :text, null: false

      timestamps()
    end

    create unique_index(:task_reports, [:task_id, :role])

    create table(:review_passes) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :round, :integer, null: false
      add :saved_at, :utc_datetime_usec, null: false
      add :head, :text
      add :finished_at, :utc_datetime_usec

      timestamps()
    end

    create unique_index(:review_passes, [:task_id, :round])

    create table(:fix_plans) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :round, :integer, null: false
      add :head, :text
      add :plan, :text
      add :covered_keys, {:array, :text}, null: false, default: []
      add :covered_titles, :jsonb, null: false, default: "{}"
      add :covered_comments, :integer, null: false, default: 0
      add :record_demo, :boolean, null: false, default: false
      add :title, :text
      add :description, :text
      add :design_changed, :boolean, null: false, default: false
      add :base_conflicts, {:array, :text}, null: false, default: []
      add :version, :integer, null: false, default: 0
      add :saved_at, :utc_datetime_usec
      add :approved_by, :text
      add :approved_at, :utc_datetime_usec
      add :findings, :jsonb, null: false, default: "[]"
      add :comments, :jsonb, null: false, default: "[]"

      timestamps()
    end

    create unique_index(:fix_plans, [:task_id])

    create table(:stage_outputs) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :position, :integer, null: false
      add :name, :text, null: false
      add :markdown, :text, null: false

      timestamps()
    end

    create unique_index(:stage_outputs, [:task_id, :position])

    create table(:qa_checklists) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :platform, :text, null: false
      add :checks, :jsonb, null: false, default: "[]"

      timestamps()
    end

    create unique_index(:qa_checklists, [:task_id, :platform])
  end
end
