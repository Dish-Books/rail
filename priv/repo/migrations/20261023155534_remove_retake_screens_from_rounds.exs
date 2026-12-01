defmodule Rail.Repo.Migrations.RemoveRetakeScreensFromRounds do
  use Ecto.Migration

  def change do
    alter table(:rounds) do
      remove :retake_screens, :boolean, null: false, default: false
    end
  end
end
