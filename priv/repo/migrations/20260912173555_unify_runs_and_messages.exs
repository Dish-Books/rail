defmodule Rail.Repo.Migrations.UnifyRunsAndMessages do
  use Ecto.Migration

  def change do
    alter table(:runs) do
      add :stage_outcome, :text, default: "in_progress", null: false

      remove :chat_usage, :map
      remove :chat_fingerprint_head_sha, :text
      remove :chat_fingerprint_dirty_digest, :text
      remove :auto_retries, :integer, default: 0, null: false
    end

    drop index(:tasks, [:stage, :stage_state])

    alter table(:tasks) do
      remove :stage_state, :text, default: "queued", null: false
      remove :stage_state_before_rebase, :text
      remove :retry_after, :utc_datetime_usec
      remove :active_chat_role_id, :text
    end

    create index(:tasks, [:stage])

    alter table(:os_processes) do
      remove :is_chat, :boolean, default: false, null: false
    end
  end
end
