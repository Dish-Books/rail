defmodule Rail.Pipeline.Utils.CiOutputFiles do
  @moduledoc """
  The full output of each platform's newest CI run on a task when it failed, at its stream path in the task's scratch
  folder, for the engineer to read and search.
  """

  import Rail.Pipeline.Utils.CiOutput

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo
  alias Rail.Tools
  alias Rail.Tools.Schemas.OsProcess

  @max_bytes 4 * 1_048_576

  @doc """
  The output of each of `task`'s platforms whose newest CI run failed, as turn files at its stream path that name the
  run, read by `read_ci_output/1`.
  """
  def ci_output_files(%Task{id: task_id}) do
    for %OsProcess{exit_code: code} = os_process <-
          [task_id: task_id, kind: :ci] |> Tools.list_os_processes() |> Enum.uniq_by(& &1.platform),
        is_integer(code) and code not in [0, -1],
        do: %{path: os_process.stream_path, ci_output: os_process.id, mode: 0o644}
  end

  @doc "CI run `os_process_id`'s output as plain text, its last 4 MB when longer, as `{:ok, text}`."
  def read_ci_output(os_process_id) do
    case Repo.get(OsProcess, os_process_id) do
      %OsProcess{} = os_process ->
        text = ci_output(os_process)
        size = byte_size(text)
        {:ok, if(size > @max_bytes, do: binary_part(text, size - @max_bytes, @max_bytes), else: text)}

      nil ->
        {:error, :not_found}
    end
  end
end
