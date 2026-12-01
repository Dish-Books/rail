defmodule Rail.Repo.Migrations.AddProjectImageToSandboxes do
  use Ecto.Migration

  def change do
    alter table(:sandboxes) do
      # Whether its image is its project's own, which carries the project's toolchains.
      add :project_image, :boolean, null: false, default: false
    end
  end
end
