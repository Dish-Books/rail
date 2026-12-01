defmodule Rail.Repo.Migrations.AddGithubRefreshTokenToUsers do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :github_refresh_token, :binary
      add :github_token_expires_at, :utc_datetime_usec
    end
  end
end
