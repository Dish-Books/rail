defmodule Rail.Repo.Migrations.RemoveIsUpdatingBranchFromTasks do
  @moduledoc false
  use Ecto.Migration

  def up do
    alter table(:tasks) do
      remove :is_updating_branch
    end
  end

  def down do
    alter table(:tasks) do
      add :is_updating_branch, :boolean, default: false, null: false
    end
  end
end
