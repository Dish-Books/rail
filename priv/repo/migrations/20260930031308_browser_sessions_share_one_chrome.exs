defmodule Rail.Repo.Migrations.BrowserSessionsShareOneChrome do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:browser_sessions) do
      add :browser_context_id, :text
      remove :os_pid, :integer
      remove :profile_path, :text
    end
  end
end
