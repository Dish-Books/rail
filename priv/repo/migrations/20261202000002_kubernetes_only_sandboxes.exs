defmodule Rail.Repo.Migrations.KubernetesOnlySandboxes do
  use Ecto.Migration

  def up do
    execute "UPDATE sandboxes SET status = 'ended', ended_at = now() WHERE status != 'ended'"

    drop_if_exists unique_index(:sandboxes, [:task_id, :platform], where: "status != 'ended'")
    drop_if_exists index(:sandboxes, [:host_id, :status])
    create unique_index(:sandboxes, [:task_id], where: "status != 'ended'")

    alter table(:sandboxes) do
      remove :engine
      remove :platform
      remove :host_id
      remove :checkout_path
      add :note, :text
    end

    alter table(:os_processes) do
      remove :runtime
      remove :container_id
      remove :os_pid
    end

    execute "DELETE FROM sandbox_hosts WHERE engine = 'k8s'"

    alter table(:sandbox_hosts) do
      remove :engine
      remove :k8s
    end

    alter table(:roles) do
      add :reserved_memory_gb, :integer, null: false, default: 4
    end

    alter table(:projects) do
      remove :toolchain_command
    end

    drop table(:toolchain_installs)
  end

  def down do
    raise Ecto.MigrationError, "Docker, local and Mac sandboxes cannot come back"
  end
end
