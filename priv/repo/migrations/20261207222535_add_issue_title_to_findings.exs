defmodule Rail.Repo.Migrations.AddIssueTitleToFindings do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:findings) do
      add :issue_title, :text
    end
  end
end
