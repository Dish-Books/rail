defmodule Rail.Repo.Migrations.AddSplitToTasks do
  use Ecto.Migration

  def change do
    alter table(:tasks) do
      add :parent_task_id, references(:tasks, on_delete: :nothing)
      add :split_position, :integer
      add :builds_on, {:array, :integer}, null: false, default: []
    end
  end
end
