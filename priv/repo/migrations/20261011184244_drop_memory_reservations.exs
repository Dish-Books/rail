defmodule Rail.Repo.Migrations.DropMemoryReservations do
  use Ecto.Migration

  def change do
    alter table(:roles) do
      remove :reserved_memory_gb, :integer, null: false, default: 2
    end

    alter table(:os_processes) do
      remove :reserved_memory_gb, :integer
    end
  end
end
