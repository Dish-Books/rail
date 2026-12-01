defmodule Rail.Repo.Migrations.RemoveAgyAndCodexBackends do
  use Ecto.Migration

  def up do
    execute "DELETE FROM backends WHERE name IN ('agy', 'codex')"
  end

  def down, do: :ok
end
