defmodule Rail.Repo.Migrations.CreateDesignOptionsAndTaskAttachments do
  @moduledoc false
  use Ecto.Migration

  def change do
    create table(:design_options) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :key, :text, null: false
      add :position, :integer, null: false
      add :title, :text, null: false
      add :summary, :text, null: false
      add :good_at, {:array, :text}, null: false, default: []
      add :costs, {:array, :text}, null: false, default: []
      add :assumptions, :text, null: false, default: ""
      add :html_version, :text, null: false
      add :screenshot_version, :text, null: false
      add :web, :boolean, null: false, default: false
      add :rows, :jsonb, null: false, default: "[]"
      add :picked_at, :utc_datetime_usec

      timestamps()
    end

    create unique_index(:design_options, [:task_id, :key])

    create table(:task_attachments) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :name, :text, null: false

      timestamps(updated_at: false)
    end

    create unique_index(:task_attachments, [:task_id, :name])
  end
end
