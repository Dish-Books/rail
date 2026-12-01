defmodule Rail.Repo.Migrations.AddWorkflowIdToIssues do
  use Ecto.Migration

  def change do
    alter table(:issues) do
      add :workflow_id, references(:workflows)
    end
  end
end
