defmodule Rail.Tools.Utils.ScratchFiles do
  @moduledoc false

  alias Rail.Pipeline
  alias Rail.Pipeline.Schemas.Task

  @doc """
  The files an agent turn on `task` reads in its pod, as an exec's `files`: what the task's rows and objects say, and
  the system prompt its launch `spec` carries, at the file its args name. A file kept in Rail's bucket or a CI run's
  events names where, as `object` or `ci_output`, for `Rail.Tools.Utils.ReadExecFiles` to read as the exec is sent.
  """
  def scratch_files(%Task{} = task, %{"args" => args} = spec) when is_list(args) do
    system_prompt =
      case {Enum.split_while(args, &(&1 != "--append-system-prompt-file")), spec["system_prompt"]} do
        {{_before, ["--append-system-prompt-file", path | _rest]}, data} when is_binary(data) ->
          [%{path: path, data: data, mode: 0o644}]

        {_no_file, _no_prompt} ->
          []
      end

    Enum.map(system_prompt ++ Pipeline.list_turn_files(task), &entry/1)
  end

  defp entry(%{path: path, data: data, mode: mode}), do: %{"path" => path, "data" => Base.encode64(data), "mode" => mode}

  defp entry(%{path: path, object: key, mode: mode} = file),
    do: Map.merge(%{"path" => path, "object" => key, "mode" => mode}, max_bytes(file))

  defp entry(%{path: path, ci_output: os_process_id, mode: mode}),
    do: %{"path" => path, "ci_output" => os_process_id, "mode" => mode}

  defp max_bytes(%{max_bytes: max_bytes}), do: %{"max_bytes" => max_bytes}
  defp max_bytes(_uncapped), do: %{}
end
