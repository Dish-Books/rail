defmodule Rail.Repo.Migrations.AddOriginToIssues do
  use Ecto.Migration

  def up do
    alter table(:issues) do
      add :origin, :text
      add :created_by_user_id, references(:users, on_delete: :nilify_all)
      add :origin_issue_id, references(:issues, on_delete: :nilify_all)
    end

    flush()

    execute "UPDATE issues SET origin = 'workflow' WHERE workflow_id IS NOT NULL"

    execute """
    UPDATE issues i SET origin = 'triage', created_by_user_id = t.issue_created_by_id
    FROM triage_items t WHERE t.created_issue_id = i.id
    """

    execute """
    UPDATE issues i SET origin = 'review', origin_issue_id = tk.issue_id
    FROM findings f JOIN tasks tk ON tk.id = f.task_id WHERE f.issue_id = i.id
    """

    execute """
    UPDATE issues i SET origin = 'curator'
    FROM learning_proposals p WHERE p.issue_id = i.id
    """

    execute """
    UPDATE issues i SET origin = 'testing', origin_issue_id = src.id
    FROM issues src
    WHERE i.origin IS NULL AND src.project_id = i.project_id AND src.id <> i.id
      AND starts_with(i.title, 'Follow-up to ' || src.identifier || ': ')
      AND position('Found while testing [' || src.identifier || '](' IN coalesce(i.description, '')) > 0
    """

    execute "UPDATE issues SET origin = 'preexisting' WHERE origin IS NULL"

    alter table(:issues) do
      modify :origin, :text, null: false
    end
  end

  def down do
    alter table(:issues) do
      remove :origin
      remove :created_by_user_id
      remove :origin_issue_id
    end
  end
end
