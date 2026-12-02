defmodule Rail.Repo.Migrations.CreateScreensAndDemos do
  use Ecto.Migration

  def change do
    create table(:screens) do
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :platform, :text, null: false, default: "web"
      add :key, :text, null: false
      add :label, :text, null: false
      add :file, :text, null: false
      add :browser, :text
      add :commit, :text
      add :taken_at, :utc_datetime_usec, null: false
      add :round, :integer, null: false, default: 0

      timestamps()
    end

    create unique_index(:screens, [:task_id, :platform, :key])

    create table(:qa_shots) do
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :file, :text, null: false

      timestamps()
    end

    create unique_index(:qa_shots, [:task_id, :file])

    create table(:demos) do
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :platform, :text, null: false, default: "web"
      add :title, :text
      add :summary, :text
      add :not_shown, :text
      add :commit, :text
      add :cuts, {:array, :integer}, null: false, default: []
      add :take_started_at, :utc_datetime_usec
      add :video, :text

      timestamps()
    end

    create unique_index(:demos, [:task_id, :platform])

    create table(:demo_beats) do
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :platform, :text, null: false, default: "web"
      add :recorded_ms, :integer, null: false
      add :video_ms, :integer
      add :text, :text, null: false
      add :criterion, :text

      timestamps()
    end

    create index(:demo_beats, [:task_id, :platform])
  end
end
