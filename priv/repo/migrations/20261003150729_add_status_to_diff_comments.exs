defmodule Rail.Repo.Migrations.AddStatusToDiffComments do
  use Ecto.Migration

  def change do
    alter table(:diff_comments) do
      add :status, :text, default: "unsent", null: false
    end
  end
end
