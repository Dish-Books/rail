defmodule Rail.Repo.Migrations.DropNode do
  use Ecto.Migration

  def up do
    drop index(:os_processes, [:node, :status])
    drop index(:browser_sessions, [:node, :status])

    alter table(:os_processes), do: remove(:node)
    alter table(:browser_sessions), do: remove(:node)
  end

  def down do
    alter table(:os_processes), do: add(:node, :text, null: false, default: "rail@localhost")
    alter table(:browser_sessions), do: add(:node, :text, null: false, default: "rail@localhost")

    create index(:os_processes, [:node, :status])
    create index(:browser_sessions, [:node, :status])
  end
end
