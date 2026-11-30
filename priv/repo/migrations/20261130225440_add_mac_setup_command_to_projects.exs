defmodule Rail.Repo.Migrations.AddMacSetupCommandToProjects do
  use Ecto.Migration

  # What a Mac host runs on the default branch to build the cache each of the project's Mac sandboxes starts from.
  def change do
    alter table(:projects) do
      add :mac_setup_command, :text
    end
  end
end
