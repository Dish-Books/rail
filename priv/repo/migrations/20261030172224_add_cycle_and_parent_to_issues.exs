defmodule Rail.Repo.Migrations.AddCycleAndParentToIssues do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:issues) do
      add :cycle_external_id, :text
      add :parent_external_id, :text
    end

    execute(
      """
      INSERT INTO oban_jobs (state, queue, worker, args, max_attempts)
      SELECT 'available', 'issues', 'Rail.Issues.Workers.LinearSync',
        jsonb_build_object(
          'project_id', p.id,
          'started_at', to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        ),
        5
      FROM projects p
      WHERE p.tracker = 'linear'
      """,
      "SELECT 1"
    )
  end
end
