defmodule Rail.Tools.Schemas.SandboxContainer do
  @moduledoc """
  One container a project's `.rail/sandbox.yml` asks for beside each of its sandboxes, such as its Postgres. There is
  no table behind this: it is read from the default branch each time a sandbox starts.

  It is said the way a Kubernetes pod's container is, so one file serves every engine. On Rail's Docker host it is a
  container of its own in the sandbox's network namespace; in a pod it is one of the pod's containers; on a Mac host,
  which runs one sandbox at a time, it runs in the Mac's Docker with its `ports` published on the Mac's loopback.
  Every way, the sandbox reaches it on `localhost` at the port it listens on.

  - `command` replaces the image's entrypoint and `args` its command, as in a pod: a `command` with no `args` runs
    without the image's command.
  - Each of `volumes` is a path in the container kept on the sandbox's disk, so it outlives the container and goes
    when the task's checkout does.
  - `ports` are the ports it listens on, as a pod's `containerPort`s: a Mac host publishes them, and waits for each
    to answer.
  - `ready` is a command run in the container, as its own user, until it exits 0; the sandbox runs nothing until then.
  """
  use Rail.Schema

  @keys ["name", "image", "command", "args", "env", "volumes", "ports", "ready"]
  # A DNS label, as a pod's container name is, and short enough to name a volume after.
  @name ~r/^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$/
  # Rail's own beside a sandbox, under these names.
  @reserved ["browser"]

  @primary_key false
  embedded_schema do
    field :name, :string
    field :image, :string
    field :command, {:array, :string}
    field :args, {:array, :string}
    field :env, {:map, :string}, default: %{}
    field :volumes, {:array, :string}, default: []
    field :ports, {:array, :integer}, default: []
    field :ready, {:array, :string}
  end

  @doc "The keys a container's entry may have."
  def keys, do: @keys

  @doc """
  Builds a container from its entry's keys, refusing one with no name or image, a name that is not a DNS label or is
  Rail's own, a command, args or ready check that is not a list of words, env that is not a map of names to values, a
  volume that is not an absolute path, or a port that is not one. An env value that YAML read as a number or a boolean is taken as its text.
  """
  def changeset(container, attrs) do
    container
    |> cast(normalize_env(attrs), [:name, :image, :command, :args, :env, :volumes, :ports, :ready])
    |> validate_required([:name, :image])
    |> validate_format(:name, @name, message: "must be lowercase letters, digits and dashes, at most 40")
    |> validate_exclusion(:name, @reserved, message: "is Rail's own")
    |> validate_change(:ready, fn :ready, ready -> if ready == [], do: [ready: "is empty"], else: [] end)
    |> validate_change(:volumes, fn :volumes, volumes ->
      case Enum.reject(volumes, &String.starts_with?(&1, "/")) do
        [] -> if length(Enum.uniq(volumes)) == length(volumes), do: [], else: [volumes: "names a path twice"]
        relative -> [volumes: "must be absolute paths, not #{Enum.join(relative, ", ")}"]
      end
    end)
    |> validate_change(:ports, fn :ports, ports ->
      case Enum.reject(ports, &(&1 in 1..65_535)) do
        [] -> []
        bad -> [ports: "must be from 1 to 65535, not #{Enum.join(bad, ", ")}"]
      end
    end)
  end

  @doc "What a Mac host's `start` and `cache` calls carry of it."
  def to_host(%__MODULE__{} = container) do
    Map.take(container, [:name, :image, :command, :args, :env, :volumes, :ports, :ready])
  end

  # Ecto's map of strings refuses `5432` or `true`, which a YAML author means as text.
  defp normalize_env(%{"env" => %{} = env} = attrs) do
    Map.put(attrs, "env", Map.new(env, fn {key, value} -> {to_string(key), scalar(value)} end))
  end

  defp normalize_env(attrs), do: attrs

  defp scalar(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp scalar(value), do: value
end
