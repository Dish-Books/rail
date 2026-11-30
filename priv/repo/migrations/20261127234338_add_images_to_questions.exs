defmodule Rail.Repo.Migrations.AddImagesToQuestions do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:questions) do
      add :images, {:array, :string}, null: false, default: []
    end
  end
end
