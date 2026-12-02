defmodule Rail.Pipeline.Utils.WriteReport do
  @moduledoc false

  alias Rail.Pipeline.Schemas.Report
  alias Rail.Pipeline.Schemas.Task
  alias Rail.Repo

  @doc """
  Saves `body` as `role`'s report on `task`, in place of the one before, and returns `:ok`.
  """
  def write_report(%Task{} = task, role, body) when is_binary(body) do
    {:ok, _report} =
      Repo.insert(%Report{project_id: task.project_id, task_id: task.id, role: role, body: body},
        on_conflict: {:replace, [:body, :updated_at]},
        conflict_target: [:task_id, :role]
      )

    :ok
  end
end
