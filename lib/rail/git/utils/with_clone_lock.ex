defmodule Rail.Git.Utils.WithCloneLock do
  @moduledoc false

  @doc """
  Runs `fun` while no other git step on the repository at `repo_path` runs: the project's clone, mostly, or a
  task's repository. Fetches, pushes and `.env` writes on one take turns, so none meets another half done.
  """
  def with_clone_lock(repo_path, fun) when is_binary(repo_path) and is_function(fun, 0) do
    :global.trans({{__MODULE__, Path.expand(repo_path)}, self()}, fun, [node()], :infinity)
  end
end
