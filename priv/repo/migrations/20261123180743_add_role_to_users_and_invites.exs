defmodule Rail.Repo.Migrations.AddRoleToUsersAndInvites do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :role, :text, null: false, default: "dev"
    end

    alter table(:invites) do
      add :role, :text, null: false, default: "dev"
    end
  end
end
