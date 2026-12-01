defmodule Rail.Repo.Migrations.AddChoiceToLearningProposals do
  use Ecto.Migration

  def change do
    alter table(:learning_proposals) do
      add :choice, :text
    end
  end
end
