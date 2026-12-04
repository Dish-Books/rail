defmodule Rail.Repo.Migrations.ReplaceUserRoleWithRoles do
  use Ecto.Migration

  def up do
    for table <- [:users, :invites] do
      alter table(table) do
        add :roles, {:array, :text}, null: false, default: fragment("'{dev}'")
      end

      flush()
      execute "UPDATE #{table} SET roles = ARRAY[role]"

      alter table(table) do
        remove :role
      end
    end
  end

  def down do
    for table <- [:users, :invites] do
      alter table(table) do
        add :role, :text, null: false, default: "dev"
      end

      flush()

      execute """
      UPDATE #{table} SET role = CASE WHEN 'dev' = ANY(roles) THEN 'dev' WHEN 'tester' = ANY(roles) THEN 'tester' ELSE roles[1] END
      """

      alter table(table) do
        remove :roles
      end
    end
  end
end
