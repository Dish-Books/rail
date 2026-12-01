defmodule Rail.Repo.Migrations.ReviewFindingDecisionIsTheHumans do
  @moduledoc false
  use Ecto.Migration

  def up do
    alter table(:review_findings) do
      modify :decision, :text, null: true
    end

    execute "UPDATE review_findings SET decision = NULL WHERE status <> 'fixed'"
  end

  def down do
    execute "UPDATE review_findings SET decision = recommendation WHERE decision IS NULL"

    alter table(:review_findings) do
      modify :decision, :text, null: false
    end
  end
end
