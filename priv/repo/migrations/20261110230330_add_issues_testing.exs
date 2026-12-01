defmodule Rail.Repo.Migrations.AddIssuesTesting do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:issues) do
      add :testing_state, :text, null: false, default: "waiting"
      add :testing_notes, :text
    end
  end
end
