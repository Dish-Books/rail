defmodule Rail.Repo.Migrations.RenameWorktreeColumns do
  use Ecto.Migration

  # A task works in a checkout of its own in its sandbox, so nothing is a git worktree, and a task's sandbox has
  # localhost to itself, so no task needs a slot of ports.
  def change do
    rename table(:tasks), :worktree_path, to: :checkout_path
    rename table(:tasks), :worktree_name, to: :branch_name
    rename table(:tasks), :worktree_setup_at, to: :setup_finished_at
    rename table(:projects), :worktree_setup_script, to: :setup_script

    drop_if_exists unique_index(:tasks, [:worktree_slot],
                     where: "worktree_slot IS NOT NULL",
                     name: :tasks_worktree_slot_index
                   )

    alter table(:tasks) do
      remove :worktree_slot, :integer
    end
  end
end
