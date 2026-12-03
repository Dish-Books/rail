defmodule Rail.Repo.Migrations.AddTrackerToProjectsAndIssues do
  @moduledoc false
  use Ecto.Migration

  def change do
    rename table(:projects), :linear_team_key, to: :key

    alter table(:projects) do
      add :tracker, :text, null: false, default: "linear"
      modify :key, :citext, from: :text
    end

    rename table(:issues), :linear_updated_at, to: :external_updated_at

    alter table(:issues) do
      add :tracker, :text, null: false, default: "linear"
      add :number, :integer
    end

    execute(
      "UPDATE oban_jobs SET worker = 'Rail.Issues.Workers.AdvanceTrackerState' WHERE worker = 'Rail.Issues.Workers.AdvanceLinearState'",
      "SELECT 1"
    )
  end
end
