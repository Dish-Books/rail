defmodule Rail.Repo.Migrations.AddReservedResourcesToSandboxes do
  use Ecto.Migration

  def change do
    alter table(:sandboxes) do
      add :reserved_cpus, :float
      add :reserved_memory_gb, :integer
    end
  end
end
