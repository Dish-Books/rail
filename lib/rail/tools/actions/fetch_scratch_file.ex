defmodule Rail.Tools.Actions.FetchScratchFile do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Tools

  @doc """
  Brings the file an agent wrote at `path`, in `task`'s scratch folder, into Rail's own copy of that folder, so what
  Rail reads from there next is what the agent left. A sandbox's scratch folder is a disk of its own; beside Rail it is
  the same folder, and there is nothing to bring. Takes `:platform`, whose sandbox wrote it, the engineer's by default.
  Returns `:ok`, `{:error, :missing}` when the sandbox has no such
  file, or `{:error, reason}`.
  """
  def fetch_scratch_file(%Task{scratch_path: scratch} = task, path, opts \\ []) when is_binary(path) do
    cond do
      not String.starts_with?(path, scratch <> "/") -> {:error, :outside_scratch}
      Rail.sandbox_runtime() == :local -> :ok
      true -> fetch(task, path, opts)
    end
  end

  defp fetch(task, path, opts) do
    case Tools.call_sandbox(task, "read", %{"path" => path}, opts) do
      {:ok, %{"data" => data}} ->
        File.mkdir_p!(Path.dirname(path))
        temporary = Path.join(Path.dirname(path), ".#{Path.basename(path)}.#{System.unique_integer([:positive])}.tmp")
        File.write!(temporary, Base.decode64!(data))
        File.rename!(temporary, path)

      {:ok, %{"missing" => true}} ->
        {:error, :missing}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
