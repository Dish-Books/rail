defmodule Rail.Repo.Migrations.AddCredentialsToBackends do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:backends) do
      add :credentials, :binary
      add :oauth_account, :map
    end
  end
end
