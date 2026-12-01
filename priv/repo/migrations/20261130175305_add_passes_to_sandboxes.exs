defmodule Rail.Repo.Migrations.AddPassesToSandboxes do
  use Ecto.Migration

  def change do
    execute "ALTER TABLE sandboxes ALTER COLUMN task_id DROP NOT NULL",
            "ALTER TABLE sandboxes ALTER COLUMN task_id SET NOT NULL"

    alter table(:sandboxes) do
      add :kind, :text, null: false, default: "task"
      add :project_id, references(:projects, on_delete: :delete_all)
      add :backend_id, references(:backends, on_delete: :nilify_all)
      add :checkout_path, :text
      add :mcp_token_hash, :binary
    end
  end
end
