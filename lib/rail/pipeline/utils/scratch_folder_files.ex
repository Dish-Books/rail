defmodule Rail.Pipeline.Utils.ScratchFolderFiles do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Task

  @folders ["attachments", "fix_plans", "learnings", "qa", "reports", "reviews", "stages"]
  @design ["design/manifest.json", "design/picked"]
  @max_bytes 10 * 1_048_576

  @doc """
  The files still read from Rail's own scratch folder for `task`, until each kind has a row or an object of its own.
  """
  def scratch_folder_files(%Task{scratch_path: scratch}) do
    folders = Enum.flat_map(@folders, &Path.wildcard(Path.join([scratch, &1, "**"]), match_dot: true))

    for path <- Enum.map(@design, &Path.join(scratch, &1)) ++ folders,
        {:ok, %File.Stat{type: :regular, size: size}} <- [File.stat(path)],
        size <= @max_bytes,
        {:ok, data} <- [File.read(path)],
        do: %{path: path, data: data, mode: 0o644}
  end
end
