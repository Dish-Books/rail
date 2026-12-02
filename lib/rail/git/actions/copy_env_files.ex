defmodule Rail.Git.Actions.CopyEnvFiles do
  @moduledoc false

  import Ecto.Query
  import Rail.Git.Utils.WithCloneLock
  import Rail.Git.Utils.WriteEnvBlock

  alias Rail.Pipeline.Schemas.Task
  alias Rail.Projects.Schemas.Project
  alias Rail.Repo

  @doc """
  Writes `project`'s `.env` into every set-up checkout of its tasks. Returns
  `{:ok, %{written: count, refused: [{checkout_path, message}]}}`.
  """
  def copy_env_files(%Project{id: project_id} = project) do
    with_clone_lock(Project.clone_path(project), fn ->
      no_script? = project.setup_script in [nil, ""]

      tasks =
        from(t in Task,
          where: t.project_id == ^project_id and is_nil(t.cleaned_up_at),
          where: ^no_script? or not is_nil(t.setup_finished_at)
        )
        |> Repo.all()
        |> Enum.filter(&Task.checkout_present?/1)

      results = for task <- tasks, do: {task.checkout_path, written(project, task, no_script?)}
      refused = for {path, {:error, message}} <- results, do: {path, message}
      {:ok, %{written: length(results) - length(refused), refused: refused}}
    end)
  end

  defp written(%Project{} = project, %Task{} = task, no_script?) do
    case write_env_block(project, task) do
      {:error, :not_running} when no_script? -> :ok
      {:error, :not_running} -> {:error, "The task's sandbox is not running, so its .env was not written."}
      written -> written
    end
  end
end
