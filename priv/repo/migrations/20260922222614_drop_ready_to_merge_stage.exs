defmodule Rail.Repo.Migrations.DropReadyToMergeStage do
  use Ecto.Migration

  def up do
    execute "UPDATE tasks SET stage = 'demo' WHERE stage = 'ready_to_merge'"
  end

  def down, do: :ok
end
