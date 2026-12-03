defmodule Rail.Repo.Migrations.IndexRolesCustomStage do
  @moduledoc false
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create unique_index(:roles, [:project_id, :custom_stage], concurrently: true)
  end
end
