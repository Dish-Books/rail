defmodule Rail.Repo.Migrations.AddPlatformsToTasks do
  use Ecto.Migration

  # RAIL-231: a task spans the platforms its paths reach, each with its own sandbox, CI, QA and demo.
  def up do
    alter table(:projects) do
      add :platform_paths, :jsonb, null: false, default: "[]"
      add :platform_settings, :jsonb, null: false, default: "[]"
      add :ci_reserved_memory_gb, :integer
    end

    # The Mac's cache command becomes iOS's and Android's toolchain command.
    execute """
    UPDATE projects SET platform_settings = jsonb_build_array(
      jsonb_build_object('id', gen_random_uuid(), 'platform', 'ios', 'toolchain_command', mac_setup_command),
      jsonb_build_object('id', gen_random_uuid(), 'platform', 'android', 'toolchain_command', mac_setup_command)
    )
    WHERE mac_setup_command IS NOT NULL AND mac_setup_command != ''
    """

    alter table(:projects) do
      remove :mac_setup_command
    end

    alter table(:tasks) do
      add :planned_platforms, {:array, :text}, null: false, default: []
      add :added_platforms, {:array, :text}, null: false, default: []
      add :platforms, {:array, :text}, null: false, default: ["web"]
      add :sandbox_platform, :text
    end

    alter table(:os_processes) do
      add :platform, :text, null: false, default: "web"
      add :reserved_memory_gb, :integer
    end

    alter table(:runs) do
      add :platform, :text
    end

    # A task has a sandbox per platform at a time; an ended one stays for the record.
    drop unique_index(:sandboxes, [:task_id], where: "status != 'ended'")
    create unique_index(:sandboxes, [:task_id, :platform], where: "status != 'ended'")
  end

  def down do
    drop unique_index(:sandboxes, [:task_id, :platform], where: "status != 'ended'")
    create unique_index(:sandboxes, [:task_id], where: "status != 'ended'")

    alter table(:runs) do
      remove :platform
    end

    alter table(:os_processes) do
      remove :platform
      remove :reserved_memory_gb
    end

    alter table(:tasks) do
      remove :planned_platforms
      remove :added_platforms
      remove :platforms
      remove :sandbox_platform
    end

    alter table(:projects) do
      add :mac_setup_command, :text
    end

    execute """
    UPDATE projects SET mac_setup_command = platform_settings->0->>'toolchain_command'
    WHERE jsonb_array_length(platform_settings) > 0
    """

    alter table(:projects) do
      remove :platform_paths
      remove :platform_settings
      remove :ci_reserved_memory_gb
    end
  end
end
