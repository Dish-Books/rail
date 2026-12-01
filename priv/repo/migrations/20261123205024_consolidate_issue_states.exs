defmodule Rail.Repo.Migrations.ConsolidateIssueStates do
  use Ecto.Migration

  def up do
    for table <- ["issues", "closed_cycle_issues"] do
      execute "UPDATE #{table} SET state = 'todo' WHERE state IN ('triage', 'backlog')"
      execute "UPDATE #{table} SET state = 'canceled' WHERE state = 'duplicate'"
    end
  end

  def down, do: :ok
end
