defmodule Rail.Repo.Migrations.AddCommitToDiffComments do
  use Ecto.Migration

  def change do
    alter table(:diff_comments) do
      add :commit, :text
    end
  end
end
