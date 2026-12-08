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

    # Send can link a finding to an existing ticket, so only the earliest finding raised
    # before its ticket existed filed it; a ticket that predates its finding was reused.
    execute """
    UPDATE issues i SET origin = 'review', origin_issue_id = first.source_issue_id
    FROM (
      SELECT DISTINCT ON (f.issue_id) f.issue_id, f.inserted_at, tk.issue_id AS source_issue_id
      FROM findings f JOIN tasks tk ON tk.id = f.task_id
      WHERE f.issue_id IS NOT NULL
      ORDER BY f.issue_id, f.inserted_at, f.id
    ) first
    WHERE first.issue_id = i.id AND i.origin IS NULL AND first.inserted_at <= i.inserted_at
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
