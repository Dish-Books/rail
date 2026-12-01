defmodule Rail.Git.Utils.SnapshotWork do
  @moduledoc false

  import Rail.Git.Utils.WipCommit

  alias Rail.Tools

  @doc """
  Commits the working tree of the checkout at `checkout` on its HEAD: untracked files in, ignored ones out. Built in an
  index of its own, so the checkout's own index, which an agent may be committing from, is left alone. A file git
  cannot read is left out rather than failing the rest. Returns `{:ok, sha}` or `{:error, output}`.
  """
  def snapshot_work(checkout) do
    index = Path.join(System.tmp_dir!(), "rail-wip-#{System.unique_integer([:positive])}.index")
    env = %{"GIT_INDEX_FILE" => index}

    try do
      with {:ok, _read} <- git(checkout, ["read-tree", "HEAD"], env),
           _added = git(checkout, ["add", "--all", "--ignore-errors"], env),
           {:ok, tree} <- git(checkout, ["write-tree"], env) do
        wip_commit(checkout, tree, "HEAD", env)
      end
    after
      File.rm(index)
    end
  end

  defp git(path, args, env) do
    case Tools.run("git", args, cd: path, env: env, stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, _code} -> {:error, String.trim(output)}
    end
  end
end
