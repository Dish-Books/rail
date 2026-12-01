defmodule Rail.Repo.Migrations.AddMacSetupCommandToProjects do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :mac_setup_command, :text
    end
  end
end
