defmodule Rail.Tools.Schemas.SandboxConfig do
  @moduledoc """
  What a project's `.rail/sandbox.yml` says, as read from its default branch when a sandbox starts: the containers
  each of its sandboxes gets beside it. Rail assumes none, Postgres included: a project with no file gets none.

      containers:
        - name: postgres
          image: pgvector/pgvector:pg17-trixie
          args: [postgres, -c, listen_addresses=localhost, -c, max_connections=200]
          env:
            POSTGRES_PASSWORD: postgres
          volumes: [/var/lib/postgresql/data]
          ports: [5432]
          ready: [pg_isready, -q, -h, 127.0.0.1, -U, postgres]

  Each entry is a `Rail.Tools.Schemas.SandboxContainer`.
  """
  use Rail.Schema

  alias Rail.Tools.Schemas.SandboxContainer

  @path ".rail/sandbox.yml"
  @keys ["containers"]

  @primary_key false
  embedded_schema do
    embeds_many :containers, SandboxContainer
  end

  @doc "Where a project keeps it, from the repository's root."
  def path, do: @path

  @doc "Reads the file's text into `{:ok, config}`, or `{:error, message}` naming what is wrong with it."
  def parse(text) when is_binary(text) do
    with true <- String.valid?(text) || {:error, "not UTF-8 text"},
         {:ok, keys} <- read_yaml(text),
         {:ok, entries} <- entries(keys),
         {:ok, containers} <- containers(entries) do
      config = %__MODULE__{} |> change() |> put_embed(:containers, containers) |> apply_changes()
      {:ok, config}
    end
  end

  # An empty file reads as an empty map: no containers, as no file is.
  defp read_yaml(text) do
    case YamlElixir.read_from_string(text) do
      {:ok, keys} -> {:ok, keys}
      {:error, error} -> {:error, "not YAML: #{Exception.message(error)}"}
    end
  end

  defp entries(%{} = keys) do
    case Map.keys(keys) -- @keys do
      [] ->
        case Map.get(keys, "containers", []) do
          entries when is_list(entries) -> {:ok, entries}
          _other -> {:error, "containers is not a list"}
        end

      unknown ->
        {:error, "keys Rail does not know: #{Enum.map_join(unknown, ", ", &inspect/1)}"}
    end
  end

  defp entries(_not_a_map), do: {:error, "not a map with containers"}

  defp containers(entries) do
    entries
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {entry, index}, {:ok, containers} ->
      case container(entry) do
        {:ok, container} -> {:cont, {:ok, [container | containers]}}
        {:error, message} -> {:halt, {:error, "container #{label(entry, index)} #{message}"}}
      end
    end)
    |> case do
      {:ok, containers} -> repeated(Enum.reverse(containers))
      {:error, message} -> {:error, message}
    end
  end

  defp container(%{} = entry) do
    case Map.keys(entry) -- SandboxContainer.keys() do
      [] ->
        %SandboxContainer{}
        |> SandboxContainer.changeset(entry)
        |> apply_action(:parse)
        |> case do
          {:ok, container} -> {:ok, container}
          {:error, changeset} -> {:error, describe(changeset)}
        end

      unknown ->
        {:error, "has keys Rail does not know: #{Enum.map_join(unknown, ", ", &inspect/1)}"}
    end
  end

  defp container(_not_a_map), do: {:error, "is not a map of name, image and the rest"}

  # Every container of a sandbox shares its loopback, so two may not listen on one port.
  defp repeated(containers) do
    name = containers |> Enum.frequencies_by(& &1.name) |> Enum.find(fn {_name, count} -> count > 1 end)
    port = containers |> Enum.flat_map(& &1.ports) |> Enum.frequencies() |> Enum.find(fn {_port, count} -> count > 1 end)

    case {name, port} do
      {{name, _count}, _port} -> {:error, "names the container #{name} twice"}
      {nil, {port, _count}} -> {:error, "names port #{port} twice"}
      {nil, nil} -> {:ok, containers}
    end
  end

  defp label(%{"name" => name}, _index) when is_binary(name), do: name
  defp label(_entry, index), do: "#{index}"

  defp describe(changeset) do
    changeset
    |> traverse_errors(fn {message, _opts} -> message end)
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end
end
