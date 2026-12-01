defmodule Rail.Repo.Migrations.KubernetesOnlySandboxes do
  use Ecto.Migration

  # Every sandbox is a pod in Rail's cluster, one per task, on one claim; the Mac only lends its simulators. A
  # sandbox on Docker or a Mac has no disk any more, so it ends: its next command makes a pod and checks the task out
  # from its repository, uncommitted work and all (refs/rail/wip). Toolchains come in each project's image.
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
      # What its pod last said, for a person: why it waits for room, or why it failed.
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

    # What a turn's pod asks the cluster for, beside its CPUs.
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
