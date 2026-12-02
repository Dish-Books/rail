defmodule Rail.Repo.Migrations.CreateBranchPushes do
  use Ecto.Migration

  def change do
    create table(:branch_pushes) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :branch, :text, null: false
      add :sha, :text, null: false

      timestamps()
    end

    create index(:branch_pushes, [:task_id, :branch])
    create index(:branch_pushes, [:project_id, :branch])
  end
end
