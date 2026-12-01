defmodule Rail.Tools.Utils.TrustWorkspace do
  @moduledoc false

  alias Rail.Tools.Schemas.Backend

  @doc """
  Marks directories as trusted in a Claude backend's own config, as accepting
  Claude Code's trust dialog there would.

  Rail's agents never see that dialog, and until a workspace is trusted Claude
  Code ignores the permissions its `.claude/settings.json` allows. Trust has to
  land in the backend's config directory, not the one the CLI uses outside Rail,
  so accepting it by hand never reaches the agents. A config that already trusts
  every directory is left alone.
  """
  def trust_workspace(%Backend{} = backend, paths) do
    config_path = Path.join(Backend.config_dir(backend), ".claude.json")
    config = read_config(config_path)

    projects =
      Enum.reduce(paths, config["projects"] || %{}, fn path, projects ->
        Map.update(projects, path, %{"hasTrustDialogAccepted" => true}, &Map.put(&1, "hasTrustDialogAccepted", true))
      end)

    if projects != config["projects"], do: write_config(config_path, Map.put(config, "projects", projects))
    :ok
  end

  defp read_config(config_path) do
    with {:ok, content} <- File.read(config_path),
         {:ok, %{} = config} <- Jason.decode(content) do
      config
    else
      _missing_or_invalid -> %{}
    end
  end

  defp write_config(config_path, config) do
    File.mkdir_p!(Path.dirname(config_path))
    tmp_path = "#{config_path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp_path, Jason.encode_to_iodata!(config, pretty: true))
    File.chmod!(tmp_path, 0o600)
    File.rename!(tmp_path, config_path)
  end
end
