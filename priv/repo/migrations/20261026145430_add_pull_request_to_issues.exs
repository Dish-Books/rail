defmodule Rail.Repo.Migrations.AddPullRequestToIssues do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:issues) do
      add :pr_number, :integer
      add :pr_url, :text
      add :pr_title, :text
    end
  end
end
