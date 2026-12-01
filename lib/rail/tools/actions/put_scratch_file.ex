defmodule Rail.Tools.Actions.PutScratchFile do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools

  @doc """
  Writes `data` at `path` in `task`'s scratch folder for an agent to read now: in Rail's own copy, and in the
  sandbox's, whose scratch folder is a disk of its own. Takes `:platform`, whose sandbox reads it, the engineer's by
  default. Returns `:ok`, or `{:error, reason}` when the sandbox could not
  be written.
  """
  def put_scratch_file(%Task{scratch_path: scratch} = task, path, data, opts) when is_binary(path) and is_binary(data) do
    if String.starts_with?(path, scratch <> "/") do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, data)

      if Rail.sandbox_runtime() == :local,
        do: :ok,
        else:
          written(
            Tools.call_sandbox(
              task,
              "write",
              %{
                "files" => [%{"path" => path, "data" => Base.encode64(data), "mode" => 0o644}]
              },
              opts
            )
          )
    else
      {:error, :outside_scratch}
    end
  end

  defp written({:ok, _result}), do: :ok
  defp written({:error, reason}), do: {:error, reason}
end
