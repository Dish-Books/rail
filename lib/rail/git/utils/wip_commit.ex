defmodule Rail.Git.Utils.WipCommit do
  @moduledoc false

  alias Rail.Tools

  # Fixed, so a snapshot of the same work is the same commit whoever's checkout it is.
  @wip_identity %{
    "GIT_AUTHOR_NAME" => "Rail",
    "GIT_AUTHOR_EMAIL" => "rail@localhost",
    "GIT_COMMITTER_NAME" => "Rail",
    "GIT_COMMITTER_EMAIL" => "rail@localhost"
  }

  @doc """
  Commits `tree` on `parent` in the repository at `path` as uncommitted work, the commit `refs/rail/wip` holds, with
  `env` set for git. Returns `{:ok, sha}` or `{:error, output}`.
  """
  def wip_commit(path, tree, parent, env \\ %{}) do
    case Tools.run("git", ["commit-tree", "--no-gpg-sign", "-p", parent, "-m", "Uncommitted work", tree],
           cd: path,
           env: Map.merge(env, @wip_identity),
           stderr_to_stdout: true
         ) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, _code} -> {:error, String.trim(output)}
    end
  end
end
