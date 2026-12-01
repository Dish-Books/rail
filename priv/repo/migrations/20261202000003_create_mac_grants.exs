defmodule Rail.Repo.Migrations.CreateMacGrants do
  use Ecto.Migration

  # A Mac lends its simulators to one task at a time, over SSH: Rail is the certificate authority, and each grant is
  # a certificate for the task's macOS user, valid until the grant ends.
  def change do
    create table(:ssh_authorities) do
      add :private_key, :binary, null: false
      add :public_key, :text, null: false

      timestamps()
    end

    create table(:mac_grants) do
      add :task_id, references(:tasks, on_delete: :delete_all), null: false
      add :os_process_id, references(:os_processes, on_delete: :nilify_all)
      add :host_id, references(:sandbox_hosts, on_delete: :delete_all), null: false
      add :sandbox_id, :text, null: false
      add :mac_user, :text
      add :serial, :bigint, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :released_at, :utc_datetime_usec

      timestamps()
    end

    # One task at a time on each Mac.
    create unique_index(:mac_grants, [:host_id], where: "released_at IS NULL", name: :mac_grants_live_host_index)
    create index(:mac_grants, [:task_id])
    create index(:mac_grants, [:os_process_id])
  end
end
