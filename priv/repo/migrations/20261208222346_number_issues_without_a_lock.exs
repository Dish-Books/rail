defmodule Rail.Repo.Migrations.NumberIssuesWithoutALock do
  @moduledoc false
  use Ecto.Migration

  def up do
    execute """
    CREATE OR REPLACE FUNCTION assign_issue_number() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.number IS NULL THEN
        SELECT coalesce(max(number), 0) + 1 INTO NEW.number FROM issues WHERE project_id = NEW.project_id;
      END IF;
      SELECT key || '-' || NEW.number INTO NEW.identifier FROM projects WHERE id = NEW.project_id;
      NEW.branch_name := trim(both '-' from lower(
        NEW.identifier || '-' ||
        trim(both '-' from left(regexp_replace(lower(NEW.title), '[^a-z0-9]+', '-', 'g'), 40))
      ));
      RETURN NEW;
    END $$
    """

    execute "DROP TRIGGER assign_issue_number ON issues"

    execute """
    CREATE TRIGGER assign_issue_number BEFORE INSERT ON issues
    FOR EACH ROW WHEN (NEW.identifier IS NULL)
    EXECUTE FUNCTION assign_issue_number()
    """
  end

  def down do
    execute """
    CREATE OR REPLACE FUNCTION assign_issue_number() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM pg_advisory_xact_lock('issues'::regclass::int, hashtext(NEW.project_id));
      SELECT coalesce(max(number), 0) + 1 INTO NEW.number FROM issues WHERE project_id = NEW.project_id;
      SELECT key || '-' || NEW.number INTO NEW.identifier FROM projects WHERE id = NEW.project_id;
      NEW.branch_name := trim(both '-' from lower(
        NEW.identifier || '-' ||
        trim(both '-' from left(regexp_replace(lower(NEW.title), '[^a-z0-9]+', '-', 'g'), 40))
      ));
      RETURN NEW;
    END $$
    """

    execute "DROP TRIGGER assign_issue_number ON issues"

    execute """
    CREATE TRIGGER assign_issue_number BEFORE INSERT ON issues
    FOR EACH ROW WHEN (NEW.number IS NULL AND NEW.identifier IS NULL)
    EXECUTE FUNCTION assign_issue_number()
    """
  end
end
