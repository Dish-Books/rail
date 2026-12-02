defmodule Rail.Repo.Migrations.MoveProjectEnvIntoDatabase do
  use Ecto.Migration

  def up do
    alter table(:projects) do
      add :env_file, :binary
    end

    flush()

    for [id, clone_path] <- repo().query!("SELECT id, clone_path FROM projects").rows,
        {:ok, text} <- [File.read(Path.join(clone_path, ".env"))] do
      start_vault()
      {:ok, encrypted} = Rail.Types.EncryptedBinary.dump(text)
      repo().query!("UPDATE projects SET env_file = $1 WHERE id = $2", [encrypted, id])
    end

    alter table(:projects) do
      remove :clone_path
    end
  end

  def down do
    alter table(:projects) do
      add :clone_path, :text, null: false, default: ""
      remove :env_file
    end
  end

  defp start_vault do
    case Rail.Vault.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end
end
