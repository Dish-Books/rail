defmodule Rail.Repo.Migrations.RemoveBackendFromSandboxes do
  use Ecto.Migration

  def change do
    alter table(:sandboxes) do
      remove :backend_id, references(:backends, on_delete: :nilify_all)
    end
  end
end
