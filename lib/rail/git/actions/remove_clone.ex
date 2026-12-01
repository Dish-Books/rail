defmodule Rail.Git.Actions.RemoveClone do
  @moduledoc false

  import Rail.Git.Utils.WithCloneLock

  alias Rail.Tools

  @doc """
  Removes a checkout of `repo_path`'s: a clone of its own is deleted, and a worktree is removed and pruned.
  """
  def remove_clone(repo_path, checkout_path, opts \\ []) when is_binary(repo_path) and is_binary(checkout_path) do
    force? = Keyword.get(opts, :force, true)
    with_clone_lock(repo_path, fn -> remove(repo_path, checkout_path, force?) end)
  end

  # A worktree's .git is a file pointing into the clone, so a .git folder is a clone of its own.
  defp remove(repo_path, checkout_path, force?) do
    if File.dir?(Path.join(checkout_path, ".git")) and Path.expand(checkout_path) != Path.expand(repo_path) do
      File.rm_rf!(checkout_path)
      :ok
    else
      remove_registered(repo_path, checkout_path, force?)
    end
  end

  defp remove_registered(repo_path, checkout_path, force?) do
    result =
      if File.dir?(checkout_path) do
        args =
          if force? do
            ["worktree", "remove", "--force", checkout_path]
          else
            ["worktree", "remove", checkout_path]
          end

        Tools.run("git", args, cd: repo_path, stderr_to_stdout: true)
      else
        {"", 0}
      end

    Tools.run("git", ["worktree", "prune"], cd: repo_path, stderr_to_stdout: true)

    case result do
      {_out, 0} ->
        :ok

      {output, _code} ->
        if File.dir?(checkout_path) do
          {:error, String.trim(output)}
        else
          :ok
        end
    end
  end
end
