defmodule Rail.Repo.Migrations.AllowMultipleBackendsPerName do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:backends) do
      add :label, :text
    end

    drop unique_index(:backends, [:name])
    create index(:backends, [:name])
  end
end
