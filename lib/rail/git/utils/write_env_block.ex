defmodule Rail.Git.Utils.WriteEnvBlock do
  @moduledoc false

  import Rail.Git.Utils.MergeEnvBlock

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @doc """
  Writes the clone's `.env` into the top of `task`'s checkout's, in its sandbox, between Rail's markers, keeping each
  of the checkout's own lines that sets no variable the clone's does, and has git ignore it. Returns `:ok`,
  `{:error, :not_running}` when the sandbox is not there to write in, or `{:error, "<path>: <reason>"}`.
  """
  # Takes no lock: callers hold the clone's.
  def write_env_block(%Project{clone_path: clone}, %Task{} = task) do
    source = Path.join(clone, ".env")

    case File.read(source) do
      {:ok, project_env} -> write(project_env, task)
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, "#{source}: #{:file.format_error(reason)}"}
    end
  end

  defp write(project_env, %Task{checkout_path: checkout_path} = task) do
    target = Path.join(checkout_path, ".env")
    exclude = Path.join(checkout_path, ".git/info/exclude")

    with {:ok, current} <- read(task, target),
         {:ok, excluded} <- read(task, exclude),
         files = [file(target, merge_env_block(project_env, current)) | exclude_file(exclude, excluded)],
         :ok <- Tools.put_sandbox_files(task, files) do
      :ok
    else
      {:error, :not_running} -> {:error, :not_running}
      {:error, reason} -> {:error, "#{target}: #{inspect(reason)}"}
    end
  end

  defp read(%Task{} = task, path) do
    case Tools.get_sandbox_file(task, path) do
      {:ok, data} -> {:ok, data}
      {:error, :missing} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp file(path, text), do: %{path: path, data: text, mode: 0o644}

  defp exclude_file(path, text) do
    lines =
      case String.trim_trailing(text || "") do
        "" -> "/.env\n"
        kept -> kept <> "\n/.env\n"
      end

    if excludes_env?(text), do: [], else: [file(path, lines)]
  end

  defp excludes_env?(text), do: is_binary(text) and "/.env" in String.split(text, ~r/\r?\n/)
end
