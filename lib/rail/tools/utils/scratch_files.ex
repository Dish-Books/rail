defmodule Rail.Tools.Utils.ScratchFiles do
  @moduledoc false

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task

  @doc """
  The files an agent turn on `task` reads in its pod, as an exec's `files`: what the task's rows and objects say, and
  its system prompt file when `args` name one.
  """
  def scratch_files(%Task{} = task, args) when is_list(args) do
    system_prompt =
      case Enum.split_while(args, &(&1 != "--append-system-prompt-file")) do
        {_before, ["--append-system-prompt-file", path | _rest]} -> prompt_file(path)
        {_all, []} -> []
      end

    for %{path: path, data: data, mode: mode} <- system_prompt ++ Pipeline.list_turn_files(task),
        do: %{"path" => path, "data" => Base.encode64(data), "mode" => mode}
  end

  defp prompt_file(path) do
    case File.read(path) do
      {:ok, data} -> [%{path: path, data: data, mode: 0o644}]
      {:error, _gone} -> []
    end
  end
end
