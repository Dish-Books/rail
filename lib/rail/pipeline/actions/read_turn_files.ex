defmodule Rail.Pipeline.Actions.ReadTurnFiles do
  @moduledoc false

  import Rail.Pipeline.Utils.CiOutputFiles

  alias Rail.Storage

  @doc """
  Reads the bytes of `files`, turn files as `Rail.Pipeline.list_turn_files/1` gives them, and returns each as
  `%{path:, data:, mode:}`. One carrying its `data` is kept as it is. One naming an `object` is read from Rail's bucket,
  a `ci_output` from that CI run's events, and a local `file` from Rail's disk. A file whose bytes are gone, or over its
  `max_bytes`, is left out. They are read side by side, in their order.
  """
  def read_turn_files(files) when is_list(files) do
    files
    |> Elixir.Task.async_stream(&read/1, max_concurrency: 8, timeout: to_timeout(minute: 1))
    |> Enum.flat_map(fn {:ok, read} -> read end)
  end

  defp read(%{data: data} = file) when is_binary(data), do: [file]
  defp read(%{object: key} = file), do: kept(file, Storage.get_object(key))
  defp read(%{ci_output: os_process_id} = file), do: kept(file, read_ci_output(os_process_id))
  defp read(%{file: path} = file), do: kept(file, File.read(path))

  defp kept(file, {:ok, _content_type, data}), do: kept(file, {:ok, data})

  defp kept(%{path: path, mode: mode} = file, {:ok, data}) do
    if byte_size(data) <= Map.get(file, :max_bytes, byte_size(data)),
      do: [%{path: path, data: data, mode: mode}],
      else: []
  end

  defp kept(_file, {:error, _gone}), do: []
end
