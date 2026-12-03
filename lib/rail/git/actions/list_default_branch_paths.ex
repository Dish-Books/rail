defmodule Rail.Git.Actions.ListDefaultBranchPaths do
  @moduledoc false

  alias Rail.Git
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @doc """
  The files among `paths` on `project`'s fetched `origin/<default_branch>`, as a `MapSet`, or nil when git cannot clone
  or read the clone, so a caller can tell "on no branch" from "could not ask".
  """
  def list_default_branch_paths(%Project{}, []), do: MapSet.new()

  def list_default_branch_paths(%Project{} = project, paths) when is_list(paths) do
    with {:ok, clone} <- Git.ensure_clone(project),
         {output, 0} <-
           Tools.run("git", ["ls-tree", "-z", "refs/remotes/origin/#{project.default_branch}", "--" | paths],
             cd: clone,
             stderr_to_stdout: true
           ) do
      output |> String.split(<<0>>, trim: true) |> Enum.flat_map(&blob_path/1) |> MapSet.new()
    else
      _unread -> nil
    end
  end

  defp blob_path(entry) do
    case String.split(entry, "\t", parts: 2) do
      [<<_mode::binary-size(6), " blob ", _object::binary>>, path] -> [path]
      _tree_or_submodule -> []
    end
  end
end
