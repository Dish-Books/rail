defmodule Rail.Repo.Migrations.DropQuestionsContextSummary do
  use Ecto.Migration

  def change do
    alter table(:questions) do
      remove :context_summary, :text
    end
  end
end
