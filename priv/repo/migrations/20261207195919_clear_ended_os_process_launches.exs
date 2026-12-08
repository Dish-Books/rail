defmodule Rail.Repo.Migrations.ClearEndedOsProcessLaunches do
  @moduledoc false
  use Ecto.Migration

  def up do
    execute(
      "UPDATE os_processes SET launch = NULL WHERE launch IS NOT NULL AND status IN ('finished', 'adopted_dead', 'failed')"
    )
  end

  def down, do: :ok
end
