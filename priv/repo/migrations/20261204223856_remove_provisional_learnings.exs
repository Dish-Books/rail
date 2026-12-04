defmodule Rail.Repo.Migrations.RemoveProvisionalLearnings do
  use Ecto.Migration

  def up do
    execute """
    UPDATE learnings SET status = 'proposed'
    WHERE status = 'provisional'
      AND EXISTS (
        SELECT 1 FROM learning_proposals p
        WHERE p.learning_id = learnings.id AND p.action = 'add' AND p.status = 'pending'
      )
    """

    execute "DELETE FROM learnings WHERE status = 'provisional'"
  end

  def down, do: :ok
end
