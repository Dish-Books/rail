defmodule Rail.Tools.Utils.ReadExecFiles do
  @moduledoc false

  alias Rail.Pipeline

  @doc """
  `exec`, a launch's decoded exec, with each of its `files` carrying its bytes as `bytes`, for the runner socket to put.
  A launch names where most bytes are kept rather than carrying them, so the row it is saved in stays small: the
  design kit (`kit`) on Rail's own disk, an `object` in Rail's bucket and a CI run's output (`ci_output`). Those are
  read here, and one whose bytes are gone is left out. A nil `exec` stays nil.
  """
  def read_exec_files(%{"files" => files} = exec) when is_list(files) do
    read =
      for %{path: path, data: data, mode: mode} <- files |> Enum.map(&turn_file/1) |> Pipeline.read_turn_files(),
          do: %{"path" => path, "bytes" => data, "mode" => mode}

    Map.put(exec, "files", read)
  end

  def read_exec_files(exec), do: exec

  defp turn_file(%{"path" => path, "mode" => mode} = file), do: Map.merge(%{path: path, mode: mode}, source(file))

  defp source(%{"data" => data}), do: %{data: Base.decode64!(data)}
  defp source(%{"kit" => name}), do: %{file: Path.join(Rail.design_kit_dir(), Path.basename(name))}

  defp source(%{"object" => key} = file),
    do: Map.reject(%{object: key, max_bytes: file["max_bytes"]}, &is_nil(elem(&1, 1)))

  defp source(%{"ci_output" => os_process_id}), do: %{ci_output: os_process_id}
end
