defmodule Rail.Tools.Utils.WithCredentials do
  @moduledoc false

  import Rail.Tools.Utils.SaveCredentials

  alias Rail.Repo
  alias Rail.Tools.Schemas.Backend

  @doc """
  Runs `fun`, which runs `backend`'s CLI, with the login stored on its row written into its config directory first,
  and stores the login the CLI leaves after. One runs per account at a time, across Rail's nodes. Returns what `fun`
  does.
  """
  def with_credentials(%Backend{id: id} = backend, fun) when is_function(fun, 0) do
    :global.trans({{:rail_claude_login, id}, self()}, fn ->
      dir = Backend.config_dir(backend)
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)

      %Backend{credentials: credentials, oauth_account: account} = Repo.get(Backend, id) || %Backend{}

      if is_binary(credentials),
        do: write(Path.join(dir, ".credentials.json"), credentials),
        else: File.rm(Path.join(dir, ".credentials.json"))

      config_path = Path.join(dir, ".claude.json")

      config =
        with {:ok, text} <- File.read(config_path),
             {:ok, %{} = config} <- Jason.decode(text) do
          config
        else
          _missing_or_invalid -> %{}
        end

      restored =
        if is_map(account), do: Map.put(config, "oauthAccount", account), else: Map.delete(config, "oauthAccount")

      if restored != config, do: write(config_path, Jason.encode!(restored))

      result = fun.()
      :ok = save_credentials(backend)
      result
    end)
  end

  defp write(path, data) do
    tmp_path = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp_path, data)
    File.chmod!(tmp_path, 0o600)
    File.rename!(tmp_path, path)
  end
end
