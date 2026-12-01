# credo:disable-for-this-file RailCredo.Checks.MigrationTimestamps
defmodule Rail.Repo.Migrations.AddTaskCleanedUpAt do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:tasks) do
      add :cleaned_up_at, :utc_datetime_usec
    end

    drop unique_index(:tasks, [:issue_id])
    create unique_index(:tasks, [:issue_id], where: "cleaned_up_at IS NULL")
  end
end
