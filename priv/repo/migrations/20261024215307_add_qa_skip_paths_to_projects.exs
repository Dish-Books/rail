defmodule Rail.Repo.Migrations.AddQaSkipPathsToProjects do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :qa_skip_paths, {:array, :text},
        null: false,
        default: ["**/*_test.exs", "**/test/**", "**/*.test.{ts,tsx,js}", "**/*.md"]
    end
  end
end
