defmodule Rail.Repo.Migrations.IndexRunEventsHumanLines do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:run_events, [:run_id, :seq],
             name: :run_events_human_lines_index,
             where: "line LIKE '[human%'",
             concurrently: true
           )
  end
end
