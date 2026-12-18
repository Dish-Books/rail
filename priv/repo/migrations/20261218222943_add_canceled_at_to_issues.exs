defmodule Rail.Repo.Migrations.AddCanceledAtToIssues do
  use Ecto.Migration

  def change do
    alter table(:issues) do
      add :canceled_at, :utc_datetime_usec
    end
  end
end
