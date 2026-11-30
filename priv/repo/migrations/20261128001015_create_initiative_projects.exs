defmodule Rail.Repo.Migrations.CreateInitiativeProjects do
  use Ecto.Migration

  def up do
    create table(:initiative_projects) do
      add :initiative_id, references(:initiatives, on_delete: :delete_all), null: false
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      timestamps()
    end

    create unique_index(:initiative_projects, [:initiative_id, :project_id])
    create index(:initiative_projects, [:project_id])

    flush()

    %{rows: rows} = repo().query!("SELECT id, project_id, inserted_at FROM initiatives")

    for [initiative_id, project_id, inserted_at] <- rows do
      repo().query!(
        """
        INSERT INTO initiative_projects (id, initiative_id, project_id, inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, $4)
        """,
        [UXID.generate!(prefix: "inp"), initiative_id, project_id, inserted_at]
      )
    end

    # Names become unique across projects, so a name two projects share takes its project's key.
    execute """
    UPDATE initiatives i SET name = i.name || ' (' || p.key || ')'
    FROM projects p
    WHERE p.id = i.project_id
      AND EXISTS (SELECT 1 FROM initiatives o WHERE o.name = i.name AND o.id <> i.id)
    """

    drop unique_index(:initiatives, [:project_id, :name])
    alter table(:initiatives), do: remove(:project_id)
    create unique_index(:initiatives, [:name])
  end

  def down do
    alter table(:initiatives) do
      add :project_id, references(:projects, on_delete: :delete_all)
    end

    execute """
    UPDATE initiatives i SET project_id = (
      SELECT ip.project_id FROM initiative_projects ip WHERE ip.initiative_id = i.id ORDER BY ip.inserted_at LIMIT 1
    )
    """

    execute "DELETE FROM initiatives WHERE project_id IS NULL"
    execute "ALTER TABLE initiatives ALTER COLUMN project_id SET NOT NULL"
    drop unique_index(:initiatives, [:name])
    create unique_index(:initiatives, [:project_id, :name])
    drop table(:initiative_projects)
  end
end
