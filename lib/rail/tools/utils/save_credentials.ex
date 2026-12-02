defmodule Rail.Tools.Utils.SaveCredentials do
  @moduledoc false

  alias Rail.Repo
  alias Rail.Tools.Schemas.Backend

  @doc """
  Stores the login the CLI left in `backend`'s config directory on its row, its credentials and its account, when it
  differs from the one stored. A login gone from the directory is stored as gone. Returns `:ok`.
  """
  def save_credentials(%Backend{id: id} = backend) do
    dir = Backend.config_dir(backend)

    credentials =
      case File.read(Path.join(dir, ".credentials.json")) do
        {:ok, text} -> text
        {:error, _missing} -> nil
      end

    account =
      with {:ok, text} <- File.read(Path.join(dir, ".claude.json")),
           {:ok, %{"oauthAccount" => %{} = account}} <- Jason.decode(text) do
        account
      else
        _none -> nil
      end

    case Repo.get(Backend, id) do
      %Backend{} = stored ->
        {:ok, _saved} =
          stored |> Backend.login_changeset(%{credentials: credentials, oauth_account: account}) |> Repo.update()

        :ok

      nil ->
        :ok
    end
  end
end
