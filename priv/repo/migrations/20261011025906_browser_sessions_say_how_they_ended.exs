defmodule Rail.Repo.Migrations.BrowserSessionsSayHowTheyEnded do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:browser_sessions) do
      add :ended_reason, :text
    end
  end
end
