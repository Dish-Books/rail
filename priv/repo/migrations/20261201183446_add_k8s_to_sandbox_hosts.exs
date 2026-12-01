defmodule Rail.Repo.Migrations.AddK8sToSandboxHosts do
  use Ecto.Migration

  # A k8s host's namespace, node pool and images: what Rail needs to run its sandboxes as pods (docs/k8s-host.md).
  def change do
    alter table(:sandbox_hosts) do
      add :k8s, :jsonb
    end
  end
end
