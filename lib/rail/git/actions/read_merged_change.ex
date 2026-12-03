defmodule Rail.Git.Actions.ReadMergedChange do
  @moduledoc false

  alias Rail.Git
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @doc """
  Fetches `project`'s default branch into its clone and returns `{:ok, text}`, commit `sha` as `git show` prints it
  against its first parent, or `{:error, output}` for anything git could not fetch or show.
  """
  def read_merged_change(%Project{} = project, sha) when is_binary(sha) do
    with :ok <- Git.fetch_default_branch(project, :clone) do
      case Tools.run("git", ["show", "--no-color", "--diff-merges=first-parent", sha, "--"],
             cd: Project.clone_path(project),
             stderr_to_stdout: true
           ) do
        {text, 0} -> {:ok, text}
        {output, _code} -> {:error, String.trim(output)}
      end
    end
  end
end
