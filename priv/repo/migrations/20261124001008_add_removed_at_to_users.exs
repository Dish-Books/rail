defmodule Rail.Repo.Migrations.AddRemovedAtToUsers do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :removed_at, :utc_datetime_usec
    end
  end
end
