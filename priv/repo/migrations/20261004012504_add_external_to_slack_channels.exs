defmodule Rail.Repo.Migrations.AddExternalToSlackChannels do
  use Ecto.Migration

  def change do
    alter table(:slack_channels) do
      add :external, :boolean, default: false, null: false
    end
  end
end
