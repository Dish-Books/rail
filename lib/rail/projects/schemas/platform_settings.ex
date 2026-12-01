defmodule Rail.Projects.Schemas.PlatformSettings do
  @moduledoc """
  How a project builds, checks and sandboxes one mobile platform: web's are the project's own fields. The toolchain
  command is what a Mac host runs on the default branch to build the project's cache (docs/mac-host.md).
  """
  use Rail.Schema

  @platforms [:ios, :android]

  embedded_schema do
    field :platform, Ecto.Enum, values: @platforms
    field :setup_script, :string
    field :toolchain_command, :string
    field :ci_command, :string
    field :ci_timeout_minutes, :integer, default: 30
    field :reserved_cpus, :integer, default: 1
    field :reserved_memory_gb, :integer
    # Added to every command's environment in this platform's sandbox, such as DEVELOPER_DIR or JAVA_HOME.
    field :env, {:map, :string}, default: %{}
  end

  @fields [
    :platform,
    :setup_script,
    :toolchain_command,
    :ci_command,
    :ci_timeout_minutes,
    :reserved_cpus,
    :reserved_memory_gb,
    :env
  ]

  def changeset(settings, attrs) do
    settings
    |> cast(env_lines(attrs), @fields)
    |> validate_required([:platform, :ci_timeout_minutes, :reserved_cpus])
    |> validate_number(:ci_timeout_minutes, greater_than: 0, message: "must be at least a minute")
    |> validate_number(:reserved_cpus, greater_than: 0, message: "must be at least 1 CPU")
    |> validate_number(:reserved_memory_gb, greater_than: 0, message: "must be at least 1 GB")
    |> validate_change(:setup_script, fn :setup_script, path ->
      if Path.type(path) == :relative and ".." not in Path.split(path),
        do: [],
        else: [setup_script: "must be a path inside the repository"]
    end)
    |> validate_change(:env, fn :env, env ->
      if Enum.all?(Map.keys(env), &String.match?(&1, ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/)),
        do: [],
        else: [env: "each line is NAME=value"]
    end)
  end

  @doc "The mobile platforms a project can have settings for."
  def platforms, do: @platforms

  # The form edits the environment one `NAME=value` to a line.
  defp env_lines(%{"env" => text} = attrs) when is_binary(text) do
    env =
      for line <- String.split(text, "\n"), line = String.trim(line), line != "", into: %{} do
        case String.split(line, "=", parts: 2) do
          [name, value] -> {String.trim(name), String.trim(value)}
          [name] -> {name <> " ", ""}
        end
      end

    %{attrs | "env" => env}
  end

  defp env_lines(attrs), do: attrs
end
