defmodule Rail.Git.Utils.WriteEnvBlock do
  @moduledoc false

  import Rail.Git.Utils.MergeEnvBlock

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @doc """
  Writes the project's `.env` into the top of `task`'s checkout's, in its sandbox, between Rail's markers, keeping each
  of the checkout's own lines that sets no variable the project's does, and has git ignore it. Returns `:ok`,
  `{:error, :not_running}` when the sandbox is not there to write in, or `{:error, "<path>: <reason>"}`.
  """
  def write_env_block(%Project{env_file: project_env}, %Task{} = task) when is_binary(project_env),
    do: write(project_env, task)

  def write_env_block(%Project{env_file: nil}, %Task{}), do: :ok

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
