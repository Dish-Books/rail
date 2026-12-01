defmodule Rail.Repo.Migrations.ClearPlanDidNotStartErrors do
  use Ecto.Migration

  def up do
    execute "UPDATE triage_items SET error = NULL WHERE error LIKE 'Created %, but Plan did not start: %'"
  end

  def down, do: :ok
end
