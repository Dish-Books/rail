defmodule Rail.Repo.Migrations.AddSkippedStepsToIssues do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:issues) do
      add :skipped_steps, {:array, :text}, null: false, default: []
    end
  end
end
