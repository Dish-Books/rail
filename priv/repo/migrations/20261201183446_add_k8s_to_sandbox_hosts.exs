defmodule Rail.Repo.Migrations.AddK8sToSandboxHosts do
  use Ecto.Migration

  def change do
    alter table(:sandbox_hosts) do
      add :k8s, :jsonb
    end
  end
end
