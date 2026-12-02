defmodule Rail.Tools.Actions.PutScratchFile do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools

  @doc """
  Writes `data` at `path` in `task`'s scratch folder in its pod, for an agent to read now. Returns `:ok`, or
  `{:error, reason}` when the sandbox could not be written.
  """
  def put_scratch_file(%Task{scratch_path: scratch} = task, path, data, _opts) when is_binary(path) and is_binary(data) do
    if String.starts_with?(path, scratch <> "/") do
      Tools.put_sandbox_files(task, [%{path: path, data: data, mode: 0o644}])
    else
      {:error, :outside_scratch}
    end
  end
end
