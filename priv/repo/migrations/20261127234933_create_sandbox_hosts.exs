defmodule Rail.Repo.Migrations.CreateSandboxHosts do
  use Ecto.Migration

  def change do
    create table(:sandbox_hosts) do
      add :name, :text, null: false
      add :engine, :text, null: false
      add :platforms, {:array, :text}, null: false, default: []
      add :connection, :text, null: false
      add :token_hash, :binary
      add :access_client_id, :text
      add :reported, :map, null: false, default: %{}
      add :connected_at, :utc_datetime_usec
      add :seen_at, :utc_datetime_usec
      add :address, :text
      add :removed_at, :utc_datetime_usec

      timestamps()
    end

    create unique_index(:sandbox_hosts, [:name], name: :sandbox_hosts_live_name_index, where: "removed_at IS NULL")
    create unique_index(:sandbox_hosts, [:token_hash])

    drop index(:sandboxes, [:host, :status])

    alter table(:sandboxes) do
      remove :host, :text, null: false, default: "local"
      add :host_id, references(:sandbox_hosts, on_delete: :restrict)
      add :platform, :text, null: false, default: "web"
      modify :image, :text, null: true, from: {:text, null: false}
      modify :volume, :text, null: true, from: {:text, null: false}
    end

    create index(:sandboxes, [:host_id, :status])
  end
end
