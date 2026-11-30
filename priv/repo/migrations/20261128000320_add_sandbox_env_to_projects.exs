defmodule Rail.Repo.Migrations.AddSandboxEnvToProjects do
  use Ecto.Migration

  # What a task's checkout gets in its .env: sandbox-only keys, encrypted. Nothing is copied from the clone's .env,
  # which may hold production's.
  def change do
    alter table(:projects) do
      add :sandbox_env, :binary
    end
  end
end
