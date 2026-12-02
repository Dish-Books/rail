defmodule Rail.Git.Actions.RemoveTaskCheckout do
  @moduledoc false

  import Rail.Git.Utils.WithCloneLock

  alias Rail.Git
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Tools

  @doc """
  Removes `task`'s repository and its sandbox, with the checkout on its disk. Returns `:ok`.
  """
  def remove_task_checkout(%Project{} = project, %Task{checkout_path: path} = task) when is_binary(path) do
    clone_path = Project.clone_path(project)
    repo = Task.repo_path(task)
    :ok = Tools.end_task_sandbox(task)
    Enum.each([path <> ".new", repo <> ".new"], &File.rm_rf!/1)
    _forgotten = :persistent_term.erase({Git, :synced, task.id})

    with_clone_lock(clone_path, fn -> File.rm_rf!(repo) end)

    with_clone_lock(clone_path, fn -> File.rm_rf!(path) end)
    _kept_unless_empty = File.rmdir(Path.dirname(path))

    :ok
  end
end
