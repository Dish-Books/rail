defmodule Rail.Repo.Migrations.CreateCommentReads do
  use Ecto.Migration

  def change do
    create table(:comment_reads) do
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :comment_id, :text, null: false

      timestamps()
    end

    create unique_index(:comment_reads, [:task_id, :user_id, :comment_id])
  end
end
