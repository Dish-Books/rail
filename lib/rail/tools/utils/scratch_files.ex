defmodule Rail.Tools.Utils.ScratchFiles do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Task

  # What Rail writes into a task's scratch folder for its agents to read. Everything else there is the agent's own,
  # on the sandbox's disk, or Rail's alone.
  @folders ["attachments", "fix_plans", "learnings", "qa", "reports", "reviews", "stages"]
  @design ["design/manifest.json", "design/picked"]
  # A file this big is no input an agent reads, and would only weigh down every turn.
  @max_bytes 10 * 1_048_576

  @doc """
  The files of Rail's scratch folder for `task` an agent turn reads, as an exec's `files`, with its system prompt file
  when `args` name one: the sandbox's scratch folder is a disk of its own, which Rail's never is.
  """
  def scratch_files(%Task{scratch_path: scratch}, args) when is_list(args) do
    system_prompt =
      case Enum.split_while(args, &(&1 != "--append-system-prompt-file")) do
        {_before, ["--append-system-prompt-file", path | _rest]} -> [path]
        {_all, []} -> []
      end

    folders = Enum.flat_map(@folders, &Path.wildcard(Path.join([scratch, &1, "**"]), match_dot: true))
    paths = system_prompt ++ Enum.map(@design, &Path.join(scratch, &1)) ++ folders

    for path <- paths,
        {:ok, %File.Stat{type: :regular, size: size}} <- [File.stat(path)],
        size <= @max_bytes,
        {:ok, data} <- [File.read(path)],
        do: %{"path" => path, "data" => Base.encode64(data), "mode" => 0o644}
  end
end
