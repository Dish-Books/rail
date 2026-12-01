defmodule Rail.Tools.Schemas.SandboxContainer do
  @moduledoc """
  A container a project's `.rail/sandbox.yml` asks for beside its runner in each task's pod, such as its database or a
  service its app calls. It shares the pod's localhost, starts before the runner, and runs with the same restrictions
  as the runner: never privileged, never root, no service account token.

  ```yaml
  containers:
    - name: postgres
      image: pgvector/pgvector:pg17-trixie
      env: {POSTGRES_PASSWORD: postgres}
      args: ["-c", "listen_addresses=localhost"]
      data: /var/lib/postgresql/data   # kept on the task's disk across its pod's restarts
      cpu: 0.25
      memory: 512Mi
      ready: {tcp: 5432}               # or {exec: [pg_isready, -h, 127.0.0.1]}
  ```

  Only these fields are taken; anything else in the file is refused, so a branch cannot ask for more than this.
  """

  @path ".rail/sandbox.yml"
  @fields ["name", "image", "command", "args", "env", "data", "cpu", "memory", "ready"]
  @reserved ["runner", "browser", "prepare"]
  @name ~r/\A[a-z0-9]([a-z0-9-]{0,40}[a-z0-9])?\z/
  @memory ~r/\A[0-9]+(\.[0-9]+)?(Ki|Mi|Gi|K|M|G)?\z/

  @enforce_keys [:name, :image]
  defstruct [:name, :image, :data, :ready, command: nil, args: nil, env: %{}, cpu: 0.1, memory: "256Mi"]

  @doc "Where in a project's repository the file is."
  def path, do: @path

  @doc """
  Reads the file's text. Returns `{:ok, containers}`, `{:ok, []}` for a file with none, or `{:error, why}` said for a
  person, naming the file.
  """
  def parse(text) when is_binary(text) do
    with {:ok, doc} <- yaml(text),
         {:ok, entries} <- containers(doc),
         {:ok, parsed} <- each(entries) do
      names = Enum.map(parsed, & &1.name)
      if names == Enum.uniq(names), do: {:ok, parsed}, else: refuse("names a container twice")
    end
  end

  defp yaml(text) do
    case YamlElixir.read_from_string(text) do
      {:ok, doc} -> {:ok, doc}
      {:error, _reason} -> refuse("is not valid YAML")
    end
  end

  # An empty or comment-only file parses as nil or an empty map, and asks for nothing.
  defp containers(doc) when doc in [nil, %{}], do: {:ok, []}
  defp containers(%{"containers" => nil} = doc) when map_size(doc) == 1, do: {:ok, []}
  defp containers(%{"containers" => list} = doc) when is_list(list) and map_size(doc) == 1, do: {:ok, list}
  defp containers(_other), do: refuse("must hold only a `containers` list")

  defp each(entries) do
    result =
      Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
        case container(entry) do
          {:ok, container} -> {:cont, {:ok, [container | acc]}}
          {:error, why} -> {:halt, {:error, why}}
        end
      end)

    with {:ok, containers} <- result, do: {:ok, Enum.reverse(containers)}
  end

  defp container(%{} = entry) do
    name = entry["name"]

    cond do
      (extra = Map.keys(entry) -- @fields) != [] -> refuse("asks for #{Enum.join(extra, ", ")}, which it may not")
      not (is_binary(name) and name =~ @name) -> refuse("has a container whose name is not a short lowercase name")
      name in @reserved -> refuse("names a container #{name}, which is Rail's")
      not (is_binary(entry["image"]) and entry["image"] != "") -> refuse("has #{name} with no image")
      true -> build(name, entry)
    end
  end

  defp container(_other), do: refuse("has a container that is not a map")

  defp build(name, entry) do
    with {:ok, command} <- strings(entry["command"], name, "command"),
         {:ok, args} <- strings(entry["args"], name, "args"),
         {:ok, env} <- env(entry["env"], name),
         {:ok, data} <- data(entry["data"], name),
         {:ok, cpu} <- cpu(entry["cpu"], name),
         {:ok, memory} <- memory(entry["memory"], name),
         {:ok, ready} <- ready(entry["ready"], name) do
      {:ok,
       %__MODULE__{
         name: name,
         image: entry["image"],
         command: command,
         args: args,
         env: env,
         data: data,
         cpu: cpu,
         memory: memory,
         ready: ready
       }}
    end
  end

  defp strings(nil, _name, _field), do: {:ok, nil}

  defp strings(list, name, field) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) or is_number(&1))),
      do: {:ok, Enum.map(list, &to_string/1)},
      else: refuse("has #{name}'s #{field} with something that is not a string")
  end

  defp strings(_other, name, field), do: refuse("has #{name}'s #{field} not as a list")

  defp env(nil, _name), do: {:ok, %{}}

  defp env(%{} = env, name) do
    if Enum.all?(env, fn {key, value} -> is_binary(key) and (is_binary(value) or is_number(value)) end),
      do: {:ok, Map.new(env, fn {key, value} -> {key, to_string(value)} end)},
      else: refuse("has #{name}'s env with a value that is not a string")
  end

  defp env(_other, name), do: refuse("has #{name}'s env not as a map")

  defp data(nil, _name), do: {:ok, nil}
  defp data("/" <> _rest = path, _name), do: {:ok, path}
  defp data(_other, name), do: refuse("has #{name}'s data not as an absolute path")

  defp cpu(nil, _name), do: {:ok, 0.1}
  defp cpu(cpu, _name) when is_number(cpu) and cpu > 0, do: {:ok, cpu}
  defp cpu(_other, name), do: refuse("has #{name}'s cpu not as a number of CPUs")

  defp memory(nil, _name), do: {:ok, "256Mi"}
  defp memory(memory, name) when is_number(memory), do: memory(to_string(memory), name)

  defp memory(memory, name) when is_binary(memory) do
    if memory =~ @memory, do: {:ok, memory}, else: refuse("has #{name}'s memory not as a quantity like 512Mi")
  end

  defp memory(_other, name), do: refuse("has #{name}'s memory not as a quantity like 512Mi")

  defp ready(nil, _name), do: {:ok, nil}
  defp ready(%{"tcp" => port} = ready, _name) when map_size(ready) == 1 and is_integer(port), do: {:ok, {:tcp, port}}

  defp ready(%{"exec" => command} = ready, name) when map_size(ready) == 1 do
    case strings(command, name, "ready exec") do
      {:ok, command} when is_list(command) and command != [] -> {:ok, {:exec, command}}
      _none -> refuse("has #{name}'s ready exec with no command")
    end
  end

  defp ready(_other, name), do: refuse("has #{name}'s ready as neither {tcp: port} nor {exec: [command]}")

  defp refuse(why), do: {:error, "#{@path} #{why}."}
end
