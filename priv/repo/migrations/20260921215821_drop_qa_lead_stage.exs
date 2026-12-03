defmodule Rail.Repo.Migrations.DropQaLeadStage do
  use Ecto.Migration

  def up do
    execute "UPDATE tasks SET stage = 'qa' WHERE stage = 'qa_lead'"
    execute "DELETE FROM roles WHERE stage = 'qa_lead'"
  end

  def down do
    raise Ecto.MigrationError,
      message: "The QA Lead stage cannot be restored: the roles bound to it were deleted."
  end
end
