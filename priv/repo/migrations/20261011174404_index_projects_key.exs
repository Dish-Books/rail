defmodule Rail.Repo.Migrations.IndexProjectsKey do
  @moduledoc false
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create unique_index(:projects, [:key], concurrently: true)
  end
end
