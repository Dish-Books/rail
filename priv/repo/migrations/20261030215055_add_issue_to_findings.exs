defmodule Rail.Repo.Migrations.AddIssueToFindings do
  use Ecto.Migration

  def change do
    alter table(:findings) do
      add :issue_id, references(:issues, on_delete: :nilify_all)
    end
  end
end
