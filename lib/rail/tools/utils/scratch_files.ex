defmodule Rail.Tools.Utils.ScratchFiles do
  @moduledoc false

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task

  @doc """
  The files an agent turn on `task` reads in its pod, as an exec's `files`: what the task's rows and objects say, and
  the system prompt its launch `spec` carries, at the file its args name.
  """
  def scratch_files(%Task{} = task, %{"args" => args} = spec) when is_list(args) do
    system_prompt =
      case {Enum.split_while(args, &(&1 != "--append-system-prompt-file")), spec["system_prompt"]} do
        {{_before, ["--append-system-prompt-file", path | _rest]}, data} when is_binary(data) ->
          [%{path: path, data: data, mode: 0o644}]

        {_no_file, _no_prompt} ->
          []
      end

    for %{path: path, data: data, mode: mode} <- system_prompt ++ Pipeline.list_turn_files(task),
        do: %{"path" => path, "data" => Base.encode64(data), "mode" => mode}
  end
end
