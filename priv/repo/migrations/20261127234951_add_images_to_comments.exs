defmodule Rail.Repo.Migrations.AddImagesToComments do
  @moduledoc false
  use Ecto.Migration

  def change do
    for table <- [:plan_comments, :diff_comments, :finding_comments, :screen_comments] do
      alter table(table) do
        add :images, {:array, :string}, null: false, default: []
      end
    end
  end
end
